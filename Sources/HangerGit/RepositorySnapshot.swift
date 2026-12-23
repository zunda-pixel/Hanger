public import Foundation
public import HangerCore

public struct RepositorySnapshot: Sendable {
  static let reference = "refs/hanger/snapshot"

  public let repository: Repository
  public let subdirectory: String
  public let missingPaths: [String]
  let commit: String
  private let scratch: URL
  private let store: Git

  public static func withSnapshot<Value>(
    of directory: URL,
    git: Git? = nil,
    _ body: (RepositorySnapshot) async throws -> Value
  ) async throws -> Value {
    let scratch = FileManager.default.temporaryDirectory.appending(
      path: "hanger-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(
      at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: scratch) }
    let git = git?.at(directory) ?? Git(directory: directory)
    return try await body(RepositorySnapshot(git: git, scratch: scratch))
  }

  private init(
    git: Git,
    scratch: URL
  ) async throws {
    let path = git.directory.path(percentEncoded: false)
    guard try await git.succeeds("rev-parse", "--is-inside-work-tree") else {
      throw GitError(
        description: """
          \(path) is not in a Git repository, so it cannot be sent. If it already exists on the \
          other Mac, use --no-copy.
          """)
    }
    let top = git.at(
      URL(filePath: try await git("rev-parse", "--show-toplevel"), directoryHint: .isDirectory))
    guard try await top.succeeds("rev-parse", "--verify", "--quiet", "HEAD^{commit}") else {
      throw GitError(description: "\(path) has no commits yet. Make one first.")
    }
    guard try await top("rev-parse", "--is-shallow-repository") == "false" else {
      throw GitError(
        description: "\(path) is a shallow clone. Run `git fetch --unshallow` first.")
    }
    guard
      try await !top.succeeds("config", "--get-regexp", #"^remote\..*\.promisor$"#)
    else {
      throw GitError(
        description: "\(path) is a partial clone. Clone it again without --filter first.")
    }
    subdirectory = try await git("rev-parse", "--show-prefix")

    let roots = try await top("rev-list", "--max-parents=0", "HEAD").split(separator: "\n")
    let origin = try? await top("config", "--get", "remote.origin.url")
    repository = Repository(
      name: top.directory.lastPathComponent, rootCommit: roots.last.map(String.init) ?? "",
      originURL: origin.flatMap(Self.shareableURL))

    let bare = scratch.appending(path: "snapshot.git", directoryHint: .isDirectory)
    let format = try await top("rev-parse", "--show-object-format")
    try await git(
      "init", "--quiet", "--bare", "--template=", "--object-format=\(format)",
      bare.path(percentEncoded: false))
    let objects = bare.appending(path: "objects", directoryHint: .isDirectory)
    store = git.at(bare)
    try await store.borrowObjects(
      from: try await top("rev-parse", "--path-format=absolute", "--git-path", "objects"))

    let isolated = top.setting(["GIT_OBJECT_DIRECTORY": objects.path(percentEncoded: false)])
    let tree = try await isolated.workingTree(scratch: scratch)
    commit = try await isolated.setting([
      "GIT_AUTHOR_NAME": "Hanger", "GIT_AUTHOR_EMAIL": "hanger@localhost",
      "GIT_COMMITTER_NAME": "Hanger", "GIT_COMMITTER_EMAIL": "hanger@localhost",
    ])("commit-tree", tree, "-p", "HEAD", "-m", "Hanger snapshot \(UUID().uuidString)")
    missingPaths = try await isolated.gitlinks(in: tree)
    self.scratch = scratch
    try await store("update-ref", Self.reference, commit)
  }

  public func bundle(excluding commits: [String]) async throws -> URL {
    let known = try await store(
      "cat-file", "--batch-check=%(objectname) %(objecttype)",
      input: commits.map { $0 + "\n" }.joined())
    let exclusions = known.split(separator: "\n").filter { $0.hasSuffix(" commit") }
      .compactMap { $0.split(separator: " ").first.map { "^\($0)" } }
    let file = scratch.appending(path: "snapshot.bundle")
    try await store.run(
      ["bundle", "create", "--quiet", file.path(percentEncoded: false), Self.reference]
        + exclusions)
    return file
  }

  static func shareableURL(_ text: String) -> String? {
    guard var components = URLComponents(string: text), components.scheme != nil else {
      let isRemote = text.firstIndex(of: ":").map { !text[..<$0].contains("/") } ?? false
      return isRemote ? text : nil
    }
    guard components.scheme != "file" else { return nil }
    components.password = nil
    if components.scheme?.hasPrefix("http") == true { components.user = nil }
    return components.string
  }
}

extension Git {
  public func borrowObjects(from objects: String) async throws {
    let path = try await self("rev-parse", "--path-format=absolute", "--git-path", "objects/info")
    let information = URL(filePath: path, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: information, withIntermediateDirectories: true)
    try Data((objects + "\n").utf8).write(to: information.appending(path: "alternates"))
  }

  public func nestedRepositories(in tree: String) async throws -> [String] {
    try await gitlinks(in: tree).filter {
      FileManager.default.fileExists(
        atPath: directory.appending(path: "\($0)/.git").path(percentEncoded: false))
    }
  }

  func gitlinks(in tree: String) async throws -> [String] {
    try await self("ls-tree", "-r", "-z", "--format=%(objectmode) %(path)", tree)
      .split(separator: "\0").filter { $0.hasPrefix("160000 ") }.map { String($0.dropFirst(7)) }
  }

  public func workingTree(scratch: URL) async throws -> String {
    let index = scratch.appending(path: "index-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: index) }
    let current = try await self("rev-parse", "--path-format=absolute", "--git-path", "index")
    if FileManager.default.fileExists(atPath: current) {
      try FileManager.default.copyItem(at: URL(filePath: current), to: index)
    }
    let isolated = setting(["GIT_INDEX_FILE": index.path(percentEncoded: false)])
    try await isolated("-c", "core.safecrlf=false", "-c", "core.splitIndex=false", "add", "--all")
    return try await isolated("write-tree")
  }
}
