import Crypto
public import Foundation
public import HangerCore
import HangerGit

struct WorkspaceError: Error, CustomStringConvertible {
  let description: String

  static func notFound(_ id: String) -> Self { Self(description: "No workspace has the ID \(id).") }
  static func inUse(_ workspace: Workspace) -> Self {
    Self(description: "A session is running in workspace \(workspace.id). Stop it first.")
  }
  static func unsaved(
    _ workspace: Workspace,
    _ work: String
  ) -> Self {
    Self(
      description: """
        Workspace \(workspace.id) has \(work) in \(workspace.path). Save them elsewhere first, or use \
        --force to discard them.
        """)
  }
  static func beingRemoved(_ workspace: Workspace) -> Self {
    Self(description: "Workspace \(workspace.id) is being removed.")
  }
  static func unreadable(
    _ paths: HangerPaths,
    _ error: any Error
  ) -> Self {
    Self(
      description: """
        \(paths.workspaceRecords.path(percentEncoded: false)) could not be read. If you move it \
        away, the copies in \(paths.workspaces.path(percentEncoded: false)) stay, but Hanger no \
        longer lists them. (\(error))
        """)
  }
  static let invalidRequest = Self(description: "The repository's description is not valid.")
}

public actor WorkspaceManager {
  private struct Record: Codable {
    let workspace: Workspace
    let snapshot: String
  }

  private static let snapshotReference = "refs/hanger/snapshot"
  private static let maximumTipCount = 256

  private let paths: HangerPaths
  private let git: Git
  private var records: [Record] = []
  private var removing: Set<String> = []
  private var last: Task<Void, Never>?

  public init(
    paths: HangerPaths,
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) {
    self.paths = paths
    git = Git(directory: paths.root, environment: environment)
      .setting(["GIT_LFS_SKIP_SMUDGE": "1"])
  }

  func open() throws {
    do {
      let data = try PrivateFile.read(paths.workspaceRecords)
      records = try data.map { try JSONDecoder().decode([Record].self, from: $0) } ?? []
    } catch {
      throw WorkspaceError.unreadable(paths, error)
    }
    if FileManager.default.fileExists(atPath: paths.uploads.path(percentEncoded: false)) {
      try FileManager.default.removeItem(at: paths.uploads)
    }
  }

  func tips(of repository: Repository) async throws -> [String] {
    let mirror = try mirror(of: repository)
    guard mirror.exists else { return [] }
    return try await mirror.git(
      "for-each-ref", "--sort=-creatordate", "--count=\(Self.maximumTipCount)",
      "--format=%(objectname)"
    ).split(separator: "\n").map(String.init)
  }

  nonisolated func receiveUpload(from connection: FrameConnection) async throws -> URL {
    try FileManager.default.createDirectory(
      at: paths.uploads, withIntermediateDirectories: true)
    let url = paths.uploads.appending(path: UUID().uuidString)
    try Data().write(to: url, options: .withoutOverwriting)
    do {
      let file = try FileHandle(forWritingTo: url)
      defer { try? file.close() }
      while case .bytes(let data) = try await nextFrame(from: connection) {
        try file.write(contentsOf: data)
      }
      return url
    } catch {
      try? FileManager.default.removeItem(at: url)
      throw error
    }
  }

  private nonisolated func nextFrame(from connection: FrameConnection) async throws -> Frame {
    guard let frame = try await connection.receive() else { throw TransportError.closed }
    return frame
  }

  func create(
    _ request: WorkspaceRequest,
    from bundle: URL
  ) async throws -> Workspace {
    try await exclusively { try await self.checkOut(request, from: bundle) }
  }

  nonisolated func validate(_ request: WorkspaceRequest) throws {
    _ = try mirror(of: request.repository)
    guard !request.subdirectory.split(separator: "/").contains("..") else {
      throw WorkspaceError.invalidRequest
    }
  }

  private func checkOut(
    _ request: WorkspaceRequest,
    from bundle: URL
  ) async throws -> Workspace {
    try validate(request)
    let repository = request.repository
    let mirror = try mirror(of: repository)
    try await prepare(mirror, for: repository)

    let id = UUID().uuidString.prefix(8).lowercased()
    let path = paths.workspaces
      .appending(path: Self.directoryName(for: repository.name))
      .appending(path: id, directoryHint: .notDirectory)
    let workspace = Workspace(
      id: id, repository: repository, branch: request.branch ?? "hanger/\(id)",
      path: path.path(percentEncoded: false),
      subdirectory: request.subdirectory.split(separator: "/").joined(separator: "/"))
    let reference = Self.reference(for: workspace)
    do {
      try await mirror.git(
        "fetch", "--quiet", "--no-tags", "--no-write-fetch-head",
        bundle.path(percentEncoded: false), "\(Self.snapshotReference):\(reference)")
      let snapshot = try await mirror.git("rev-parse", "--verify", reference)
      let head = try await mirror.git("rev-parse", "--verify", "\(snapshot)^")
      try await mirror.git("update-ref", "refs/hanger/base", head)

      try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
      let git = git.at(path)
      try await git(
        "init", "--quiet", "--object-format=\(repository.objectFormat)",
        "--initial-branch=\(workspace.branch)")
      try await git.borrowObjects(
        from: mirror.url.appending(path: "objects").path(percentEncoded: false))
      if let origin = repository.originURL {
        try await git("config", "remote.origin.url", origin)
        try await git("config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*")
      }
      try await git("reset", "--quiet", "--hard", snapshot)
      try await git("reset", "--quiet", "--mixed", head)
      try FileManager.default.createDirectory(
        at: URL(filePath: workspace.directory), withIntermediateDirectories: true)
      try save(records + [Record(workspace: workspace, snapshot: snapshot)])
    } catch {
      await discard(workspace, in: mirror)
      throw error
    }
    return workspace
  }

  func statuses(isInUse: (Workspace) -> Bool) async -> [WorkspaceStatus] {
    let workspaces = records.map(\.workspace)
    let sizes = await withTaskGroup { group in
      for workspace in workspaces {
        group.addTask { (workspace.id, await Self.byteCount(of: workspace.path)) }
      }
      return await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
    }
    return workspaces.map {
      WorkspaceStatus(workspace: $0, isInUse: isInUse($0), byteCount: sizes[$0.id] ?? 0)
    }
  }

  func remove(
    _ id: String,
    force: Bool,
    isInUse: @escaping @Sendable (Workspace) async -> Bool
  ) async throws -> Workspace {
    guard let record = records.first(where: { $0.workspace.id == id }), !removing.contains(id)
    else { throw WorkspaceError.notFound(id) }
    let workspace = record.workspace
    removing.insert(id)
    defer { removing.remove(id) }
    guard await !isInUse(workspace) else { throw WorkspaceError.inUse(workspace) }
    if !force, let work = try await unsavedWork(in: record) {
      throw WorkspaceError.unsaved(workspace, work)
    }
    guard await !isInUse(workspace) else { throw WorkspaceError.inUse(workspace) }
    await discard(workspace, in: try mirror(of: workspace.repository))
    guard !FileManager.default.fileExists(atPath: workspace.path) else {
      throw WorkspaceError(description: "\(workspace.path) could not be deleted.")
    }
    try save(records.filter { $0.workspace.id != id })
    return workspace
  }

  func requireAvailable(_ directory: String) throws {
    for record in records
    where removing.contains(record.workspace.id) && record.workspace.contains(directory) {
      throw WorkspaceError.beingRemoved(record.workspace)
    }
  }

  private func unsavedWork(in record: Record) async throws -> String? {
    guard FileManager.default.fileExists(atPath: record.workspace.path) else { return nil }
    let git = git.at(URL(filePath: record.workspace.path, directoryHint: .isDirectory))
    let scratch = paths.uploads
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)

    let saved = [
      try await git("rev-parse", "--verify", "\(record.snapshot)^{tree}"),
      try await git("rev-parse", "--verify", "\(record.snapshot)^^{tree}"),
      try await git("rev-parse", "--verify", "HEAD^{tree}"),
    ]
    guard let tree = try? await git.workingTree(scratch: scratch),
      let staged = try? await git("write-tree"),
      saved.contains(tree), saved.contains(staged)
    else { return "uncommitted changes" }
    if let commits = try await git.unpushedCommits(besides: [record.snapshot]) { return commits }

    for path in try await git.nestedRepositories(in: tree) {
      let nested = git.at(git.directory.appending(path: path, directoryHint: .isDirectory))
      if let work = try await nested.unsavedWork() { return "\(work) in \(path)," }
    }
    return nil
  }

  private func discard(
    _ workspace: Workspace,
    in mirror: Mirror
  ) async {
    if FileManager.default.fileExists(atPath: workspace.path) {
      try? FileManager.default.removeItem(atPath: workspace.path)
    }
    _ = try? await mirror.git("update-ref", "-d", Self.reference(for: workspace))
    let parent = URL(filePath: workspace.path).deletingLastPathComponent()
    unsafe rmdir(parent.path(percentEncoded: false))
  }

  private struct Mirror {
    let url: URL
    let git: Git

    var exists: Bool {
      FileManager.default.fileExists(
        atPath: url.appending(path: "HEAD").path(percentEncoded: false))
    }
  }

  private nonisolated func mirror(of repository: Repository) throws -> Mirror {
    let root = repository.rootCommit
    guard [40, 64].contains(root.utf8.count),
      root.utf8.allSatisfy({ Character(UnicodeScalar($0)).isHexDigit })
    else { throw WorkspaceError.invalidRequest }
    let digest = SHA256.hash(data: Data("\(root)\n\(repository.originURL ?? "")".utf8))
    let name = digest.map { String($0 >> 4, radix: 16) + String($0 & 15, radix: 16) }.joined()
      .prefix(20)
    let url = paths.repositories.appending(path: "\(name).git", directoryHint: .isDirectory)
    return Mirror(url: url, git: git.at(url))
  }

  private func prepare(
    _ mirror: Mirror,
    for repository: Repository
  ) async throws {
    guard !mirror.exists else { return }
    try FileManager.default.createDirectory(at: mirror.url, withIntermediateDirectories: true)
    try await mirror.git(
      "init", "--quiet", "--bare", "--object-format=\(repository.objectFormat)")
    try await mirror.git("config", "gc.pruneExpire", "never")
  }

  private func save(_ records: [Record]) throws {
    try PrivateFile.write(JSONEncoder().encode(records), to: paths.workspaceRecords)
    self.records = records
  }

  private func exclusively<Value: Sendable>(
    _ operation: @escaping @Sendable () async throws -> Value
  ) async throws -> Value {
    let previous = last
    let task = Task {
      await previous?.value
      return try await operation()
    }
    last = Task { _ = await task.result }
    return try await task.value
  }

  private static func reference(for workspace: Workspace) -> String {
    "refs/hanger/snapshots/\(workspace.id)"
  }

  static func directoryName(for name: String) -> String {
    let allowed = name.unicodeScalars.map { scalar in
      CharacterSet.alphanumerics.contains(scalar) || "-_.".unicodeScalars.contains(scalar)
        ? Character(scalar) : "-"
    }
    let name = String(String(allowed).prefix(64).drop { $0 == "." })
    return name.isEmpty ? "repository" : name
  }

  @concurrent
  private static func byteCount(of path: String) async -> Int64 {
    let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey]
    let files = FileManager.default.enumerator(
      at: URL(filePath: path, directoryHint: .isDirectory), includingPropertiesForKeys: keys)
    var count: Int64 = 0
    while let file = files?.nextObject() as? URL {
      count += Int64((try? file.resourceValues(forKeys: Set(keys)))?.totalFileAllocatedSize ?? 0)
    }
    return count
  }
}

extension Repository {
  fileprivate var objectFormat: String { rootCommit.utf8.count == 64 ? "sha256" : "sha1" }
}

extension Git {
  fileprivate func unpushedCommits(besides known: [String]) async throws -> String? {
    let exclusions = ["--not"] + known + ["--remotes"]
    if try await !run(["rev-list", "--max-count=1", "HEAD", "--all"] + exclusions).isEmpty {
      return "commits or stashes that were not pushed"
    }
    if try await !run(["rev-list", "--max-count=1", "--reflog"] + exclusions).isEmpty {
      return "abandoned commits that were not pushed"
    }
    return nil
  }

  fileprivate func unsavedWork() async throws -> String? {
    guard try await self("status", "--porcelain", "--ignore-submodules=none").isEmpty else {
      return "uncommitted changes"
    }
    if let commits = try await unpushedCommits(besides: []) { return commits }
    for path in try await nestedRepositories(in: "HEAD") {
      let nested = at(directory.appending(path: path, directoryHint: .isDirectory))
      if let work = try await nested.unsavedWork() { return work }
    }
    return nil
  }
}
