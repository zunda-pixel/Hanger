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
  static func unsaved(_ workspace: Workspace) -> Self {
    Self(
      description: """
        Workspace \(workspace.id) has work that is saved nowhere else, in \(workspace.path). Push \
        it first, or use --force to discard it.
        """)
  }
  static func branchExists(_ branch: String) -> Self {
    Self(
      description: "A workspace of this repository already uses the branch “\(branch)”.")
  }
  static let invalidRequest = Self(description: "The repository's description is not valid.")
}

public actor WorkspaceManager {
  private struct Record: Codable {
    let workspace: Workspace
    let head: String
    let tree: String
  }

  private static let snapshotReference = "refs/hanger/snapshot"
  private static let maximumTipCount = 256

  private let paths: HangerPaths
  private let git: Git
  private var records: [Record] = []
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
    records = try PrivateFile.decode([Record].self, from: paths.workspaceRecords) ?? []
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

  private func checkOut(
    _ request: WorkspaceRequest,
    from bundle: URL
  ) async throws -> Workspace {
    let mirror = try mirror(of: request.repository)
    let components = request.subdirectory.split(separator: "/")
    guard !components.contains("..") else { throw WorkspaceError.invalidRequest }
    try await prepare(mirror, for: request.repository)

    let id = UUID().uuidString.prefix(8).lowercased()
    let branch = request.branch ?? "hanger/\(id)"
    guard try await !mirror.git.succeeds("show-ref", "--verify", "--quiet", "refs/heads/\(branch)")
    else { throw WorkspaceError.branchExists(branch) }
    let path = paths.workspaces
      .appending(path: Self.directoryName(for: request.repository.name))
      .appending(path: id, directoryHint: .notDirectory)
    let workspace = Workspace(
      id: id, repository: request.repository, branch: branch,
      path: path.path(percentEncoded: false))
    let reference = Self.reference(for: workspace)
    do {
      try await mirror.git(
        "fetch", "--quiet", "--no-tags", "--no-write-fetch-head",
        bundle.path(percentEncoded: false), "\(Self.snapshotReference):\(reference)")
      let head = try await mirror.git("rev-parse", "--verify", "\(reference)^")
      let tree = try await mirror.git("rev-parse", "--verify", "\(reference)^{tree}")
      try await mirror.git("update-ref", "refs/hanger/base", head)
      try FileManager.default.createDirectory(
        at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
      try await mirror.git(
        "worktree", "add", "--quiet", "--no-track", "-b", branch, workspace.path, reference)
      try await git.at(path)("reset", "--quiet", "--mixed", head)
      try FileManager.default.createDirectory(
        at: path.appending(path: components.joined(separator: "/")),
        withIntermediateDirectories: true)
      try save(records + [Record(workspace: workspace, head: head, tree: tree)])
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
    try await exclusively {
      guard let record = await self.records.first(where: { $0.workspace.id == id }) else {
        throw WorkspaceError.notFound(id)
      }
      guard await !isInUse(record.workspace) else { throw WorkspaceError.inUse(record.workspace) }
      if !force, try await self.hasUnsavedWork(record) {
        throw WorkspaceError.unsaved(record.workspace)
      }
      await self.discard(record.workspace, in: try self.mirror(of: record.workspace.repository))
      try await self.forget(record.workspace)
      return record.workspace
    }
  }

  private func forget(_ workspace: Workspace) throws {
    guard !FileManager.default.fileExists(atPath: workspace.path) else {
      throw WorkspaceError(description: "\(workspace.path) could not be deleted.")
    }
    try save(records.filter { $0.workspace.id != workspace.id })
  }

  private func hasUnsavedWork(_ record: Record) async throws -> Bool {
    let workspace = record.workspace
    guard FileManager.default.fileExists(atPath: workspace.path) else { return false }
    let git = git.at(URL(filePath: workspace.path, directoryHint: .isDirectory))
    let branch = "refs/heads/\(workspace.branch)"
    let hasBranch = try await git.succeeds("show-ref", "--verify", "--quiet", branch)
    let commits = try await git.run(
      ["rev-list", "--max-count=1", "HEAD"] + (hasBranch ? [branch] : [])
        + ["--not", record.head, "--remotes"])
    guard commits.isEmpty else { return true }
    let scratch = paths.uploads
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    let tree = try await git.workingTree(scratch: scratch)
    let committed = try await git("rev-parse", "--verify", "HEAD^{tree}")
    return tree != record.tree && tree != committed
  }

  private func discard(
    _ workspace: Workspace,
    in mirror: Mirror
  ) async {
    _ = try? await mirror.git("worktree", "remove", "--force", "--force", workspace.path)
    if FileManager.default.fileExists(atPath: workspace.path) {
      try? FileManager.default.removeItem(atPath: workspace.path)
    }
    _ = try? await mirror.git("worktree", "prune")
    _ = try? await mirror.git("branch", "--quiet", "-D", workspace.branch)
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
    let format = repository.rootCommit.utf8.count == 64 ? "sha256" : "sha1"
    try await mirror.git("init", "--quiet", "--bare", "--object-format=\(format)")
    guard let origin = repository.originURL else { return }
    try await mirror.git("config", "remote.origin.url", origin)
    try await mirror.git("config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*")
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
