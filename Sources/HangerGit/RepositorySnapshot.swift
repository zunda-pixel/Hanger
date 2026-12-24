public import Foundation
public import HangerCore

public struct RepositorySnapshot: Sendable {
  static let reference = "refs/hanger/snapshot"

  public let root: URL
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
          \(path) is not in a Git repository, so it cannot be copied. If the Mac to run on already \
          has it, start the session without a copy.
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
    root = top.directory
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
    missingPaths = try await isolated.gitlinks(in: tree).map(\.path)
    self.scratch = scratch
    try await store("update-ref", Self.reference, commit)
  }

  public func bundle(excluding commits: [String]) async throws -> URL {
    let exclusions = try await store.existingCommits(commits).map { "^\($0)" }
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

  public func nestedRepositories(in tree: String) async throws -> [URL] {
    try await gitlinks(in: tree).map {
      directory.appending(path: $0.path, directoryHint: .isDirectory)
    }.filter {
      FileManager.default.fileExists(
        atPath: $0.appending(path: ".git").path(percentEncoded: false))
    }
  }

  public func linkedWorktrees() async throws -> [URL] {
    try await self("worktree", "list", "--porcelain", "-z").split(separator: "\0")
      .filter { $0.hasPrefix("worktree ") }.dropFirst()
      .map { URL(filePath: String($0.dropFirst(9)), directoryHint: .isDirectory) }
      .filter { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
  }

  public func submoduleStores() async throws -> [URL] {
    let common = try await self("rev-parse", "--path-format=absolute", "--git-common-dir")
    let modules = URL(filePath: common, directoryHint: .isDirectory).appending(path: "modules")
    guard let files = FileManager.default.enumerator(at: modules, includingPropertiesForKeys: nil)
    else { return [] }
    var stores: [URL] = []
    while let file = files.nextObject() as? URL {
      let objects = file.deletingLastPathComponent().appending(path: "objects")
      if file.lastPathComponent == "HEAD",
        FileManager.default.fileExists(atPath: objects.path(percentEncoded: false))
      {
        stores.append(file.deletingLastPathComponent())
      }
    }
    return stores.sorted { $0.pathComponents.count < $1.pathComponents.count }
  }

  private func revealHidden() async throws {
    let hidden = try await self("ls-files", "-v", "-z").split(separator: "\0")
      .filter { $0.first == "S" || $0.first?.isLowercase == true }
      .map { String($0.dropFirst(2)) }
      .filter {
        FileManager.default.fileExists(
          atPath: directory.appending(path: $0).path(percentEncoded: false))
      }
    guard !hidden.isEmpty else { return }
    for flag in ["--no-assume-unchanged", "--no-skip-worktree"] {
      try await self(
        "update-index", flag, "-z", "--stdin", input: hidden.map { $0 + "\0" }.joined())
    }
  }

  public func gitlinks(in tree: String) async throws -> [(path: String, commit: String)] {
    try await self("ls-tree", "-r", "-z", tree).split(separator: "\0").compactMap { entry in
      let parts = entry.split(separator: "\t", maxSplits: 1)
      guard entry.hasPrefix("160000 "), parts.count == 2 else { return nil }
      return (String(parts[1]), String(parts[0].split(separator: " ")[2]))
    }
  }

  public func existingCommits(_ commits: some Collection<String>) async throws -> [String] {
    try await self(
      "cat-file", "--batch-check=%(objectname) %(objecttype)",
      input: commits.map { $0 + "\n" }.joined()
    ).split(separator: "\n").filter { $0.hasSuffix(" commit") }
      .compactMap { $0.split(separator: " ").first.map(String.init) }
  }

  public func workingTree(
    scratch: URL,
    revealingHidden: Bool = false
  ) async throws -> String {
    let index = scratch.appending(path: "index-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: index) }
    let current = try await self("rev-parse", "--path-format=absolute", "--git-path", "index")
    if FileManager.default.fileExists(atPath: current) {
      try FileManager.default.copyItem(at: URL(filePath: current), to: index)
    }
    let isolated = setting(["GIT_INDEX_FILE": index.path(percentEncoded: false)])
    if revealingHidden { try await isolated.revealHidden() }
    try await isolated("-c", "core.safecrlf=false", "-c", "core.splitIndex=false", "add", "--all")
    return try await isolated("write-tree")
  }
}
