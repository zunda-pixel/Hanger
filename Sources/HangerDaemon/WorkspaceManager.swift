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
  static func building(_ workspace: Workspace) -> Self {
    Self(description: "A build is running in workspace \(workspace.id). Try again once it is done.")
  }
  static func onlyForBuilds(_ workspace: Workspace) -> Self {
    Self(
      description: """
        Workspace \(workspace.id) is for builds, and the next one overwrites it. Start the session \
        without --workspace to give it its own copy.
        """)
  }
  static func unsaved(
    _ workspace: Workspace,
    _ work: String
  ) -> Self {
    Self(
      description: """
        Workspace \(workspace.id) has \(work). It is at \(workspace.path). Save them elsewhere first, or use \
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
    let tree: String
  }

  private static let snapshotReference = "refs/hanger/snapshot"
  private static let maximumTipCount = 256

  private let paths: HangerPaths
  private let git: Git
  private var records: [Record] = []
  private var removing: Set<String> = []
  private var borrowed: Set<String> = []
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

  func borrow(
    _ request: WorkspaceRequest,
    from bundle: URL
  ) async throws -> Workspace {
    try await exclusively { try await self.checkOutForBuild(request, from: bundle) }
  }

  func giveBack(_ workspace: Workspace) {
    borrowed.remove(workspace.id)
  }

  private func checkOutForBuild(
    _ request: WorkspaceRequest,
    from bundle: URL
  ) async throws -> Workspace {
    try validate(request)
    let idle = records.filter { record in
      let workspace = record.workspace
      return workspace.purpose == .builds
        && workspace.repository.rootCommit == request.repository.rootCommit
        && workspace.repository.originURL == request.repository.originURL
        && !borrowed.contains(workspace.id) && !removing.contains(workspace.id)
        && FileManager.default.fileExists(atPath: workspace.path)
    }
    for record in idle {
      borrowed.insert(record.workspace.id)
      if let workspace = try? await update(record, to: request, from: bundle) { return workspace }
      borrowed.remove(record.workspace.id)
    }
    let workspace = try await checkOut(request, from: bundle, purpose: .builds)
    borrowed.insert(workspace.id)
    return workspace
  }

  private func update(
    _ record: Record,
    to request: WorkspaceRequest,
    from bundle: URL
  ) async throws -> Workspace {
    let old = record.workspace
    let workspace = Workspace(
      id: old.id, repository: request.repository, branch: old.branch, path: old.path,
      subdirectory: Self.subdirectory(of: request), createdAt: old.createdAt, purpose: .builds)
    let mirror = try mirror(of: request.repository)
    do {
      let git = git.at(URL(filePath: workspace.path, directoryHint: .isDirectory))
      try await git("reset", "--quiet", "--mixed", record.snapshot)
      let (snapshot, head) = try await fetch(bundle, for: workspace, into: mirror)
      try await git("reset", "--quiet", "--hard", snapshot)
      try await git("clean", "--quiet", "-ffd")
      let record = try await finish(workspace, git: git, snapshot: snapshot, head: head)
      try save(records.map { $0.workspace.id == workspace.id ? record : $0 })
    } catch {
      await discard(workspace, in: mirror)
      if !FileManager.default.fileExists(atPath: workspace.path) {
        try save(records.filter { $0.workspace.id != workspace.id })
      }
      throw error
    }
    return workspace
  }

  nonisolated func validate(_ request: WorkspaceRequest) throws {
    _ = try mirror(of: request.repository)
    guard !request.subdirectory.split(separator: "/").contains("..") else {
      throw WorkspaceError.invalidRequest
    }
  }

  private func checkOut(
    _ request: WorkspaceRequest,
    from bundle: URL,
    purpose: Workspace.Purpose? = nil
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
      subdirectory: Self.subdirectory(of: request), purpose: purpose)
    do {
      let (snapshot, head) = try await fetch(bundle, for: workspace, into: mirror)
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
      try save(
        records + [try await finish(workspace, git: git, snapshot: snapshot, head: head)])
    } catch {
      await discard(workspace, in: mirror)
      throw error
    }
    return workspace
  }

  private func fetch(
    _ bundle: URL,
    for workspace: Workspace,
    into mirror: Mirror
  ) async throws -> (snapshot: String, head: String) {
    let reference = Self.reference(for: workspace)
    try await mirror.git(
      "fetch", "--quiet", "--no-tags", "--no-write-fetch-head",
      bundle.path(percentEncoded: false), "+\(Self.snapshotReference):\(reference)")
    let snapshot = try await mirror.git("rev-parse", "--verify", reference)
    let head = try await mirror.git("rev-parse", "--verify", "\(snapshot)^")
    try await mirror.git("update-ref", "refs/hanger/base", head)
    return (snapshot, head)
  }

  private func finish(
    _ workspace: Workspace,
    git: Git,
    snapshot: String,
    head: String
  ) async throws -> Record {
    try await git("reset", "--quiet", "--mixed", head)
    try FileManager.default.createDirectory(
      at: URL(filePath: workspace.directory), withIntermediateDirectories: true)
    try createScratch()
    let tree = try await git.workingTree(scratch: paths.uploads)
    return Record(workspace: workspace, snapshot: snapshot, tree: tree)
  }

  private static func subdirectory(of request: WorkspaceRequest) -> String {
    request.subdirectory.split(separator: "/").joined(separator: "/")
  }

  func statuses(isInUse: (Workspace) -> Bool) async -> [WorkspaceStatus] {
    let workspaces = records.map(\.workspace)
    let directories = workspaces.map {
      (id: $0.id, paths: [$0.path, paths.buildOutput(of: $0).directoryPath])
    }
    let sizes = await withTaskGroup { group in
      for directory in directories {
        group.addTask { (directory.id, await Self.byteCount(of: directory.paths)) }
      }
      return await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
    }
    return workspaces.map {
      WorkspaceStatus(
        workspace: $0, isInUse: borrowed.contains($0.id) || isInUse($0),
        byteCount: sizes[$0.id] ?? 0)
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
    if !force, workspace.purpose != .builds, let work = try await unsavedWork(in: record) {
      throw WorkspaceError.unsaved(workspace, work)
    }
    guard await !isInUse(workspace) else { throw WorkspaceError.inUse(workspace) }
    guard !borrowed.contains(id) else { throw WorkspaceError.building(workspace) }
    await discard(workspace, in: try mirror(of: workspace.repository))
    guard !FileManager.default.fileExists(atPath: workspace.path) else {
      throw WorkspaceError(description: "\(workspace.path) could not be deleted.")
    }
    try save(records.filter { $0.workspace.id != id })
    return workspace
  }

  func availableWorkspace(containing directory: String) throws -> Workspace? {
    guard let workspace = records.map(\.workspace).first(where: { $0.contains(directory) })
    else { return nil }
    if workspace.purpose == .builds { throw WorkspaceError.onlyForBuilds(workspace) }
    if removing.contains(workspace.id) { throw WorkspaceError.beingRemoved(workspace) }
    return workspace
  }

  private func createScratch() throws {
    try FileManager.default.createDirectory(at: paths.uploads, withIntermediateDirectories: true)
  }

  private func unsavedWork(in record: Record) async throws -> String? {
    guard FileManager.default.fileExists(atPath: record.workspace.path) else { return nil }
    try createScratch()
    let root = git.at(
      URL(filePath: record.workspace.path, directoryHint: .isDirectory).resolvingSymlinksInPath())
    let rootPath = Self.path(of: root.directory)
    let original = [
      record.tree,
      try await root("rev-parse", "--verify", "\(record.snapshot)^{tree}"),
      try await root("rev-parse", "--verify", "\(record.snapshot)^^{tree}"),
    ]
    var known: Set = [
      record.snapshot, try await root("rev-parse", "--verify", "\(record.snapshot)^"),
    ]
    var pending = [root.directory]
    var visited: Set<String> = []
    while let directory = pending.popLast()?.resolvingSymlinksInPath() {
      let path = Self.path(of: directory)
      guard visited.insert(path).inserted else { continue }
      guard path == rootPath || path.hasPrefix(rootPath + "/") else {
        return "a worktree that depends on it at \(path)"
      }
      let place = path == rootPath ? "" : " in \(path.dropFirst(rootPath.count))"
      let git = root.at(directory)
      guard let tree = try? await git.workingTree(scratch: paths.uploads, revealingHidden: true),
        let staged = try? await git("write-tree"),
        let committed = try? await git("rev-parse", "--verify", "HEAD^{tree}"),
        Set([tree, staged]).isSubset(of: original + [committed])
      else { return "uncommitted changes\(place)" }
      known.formUnion(try await git.submoduleCommits(recordedBy: known))
      if try await git.hasUnpushedCommits(besides: known) {
        return "commits or stashes\(place) that are on no remote branch"
      }
      for module in try await git.submoduleStores() {
        let store = git.at(module).setting([
          "GIT_DIR": module.path(percentEncoded: false),
          "GIT_WORK_TREE": module.path(percentEncoded: false),
        ])
        known.formUnion(try await store.submoduleCommits(recordedBy: known))
        if try await store.hasUnpushedCommits(besides: known) {
          return "commits or stashes in the submodule \(module.lastPathComponent) that are on no "
            + "remote branch"
        }
      }
      pending += try await git.nestedRepositories(in: tree) + git.linkedWorktrees()
    }
    return nil
  }

  private static func path(of directory: URL) -> String {
    let path = directory.resolvingSymlinksInPath().path(percentEncoded: false)
    return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
  }

  private func discard(
    _ workspace: Workspace,
    in mirror: Mirror
  ) async {
    for path in [workspace.path, paths.buildOutput(of: workspace).directoryPath]
    where FileManager.default.fileExists(atPath: path) {
      try? FileManager.default.removeItem(atPath: path)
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
    if !mirror.exists {
      try FileManager.default.createDirectory(at: mirror.url, withIntermediateDirectories: true)
      try await mirror.git(
        "init", "--quiet", "--bare", "--object-format=\(repository.objectFormat)")
    }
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
  private static func byteCount(of paths: [String]) async -> Int64 {
    paths.reduce(0) { $0 + byteCount(of: $1) }
  }

  private static func byteCount(of path: String) -> Int64 {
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

extension HangerPaths {
  func buildOutput(of workspace: Workspace) -> URL {
    URL(filePath: "\(workspace.path)-output", directoryHint: .isDirectory)
  }
}

extension Repository {
  fileprivate var objectFormat: String { rootCommit.utf8.count == 64 ? "sha256" : "sha1" }
}

extension Git {
  fileprivate func submoduleCommits(recordedBy commits: Set<String>) async throws -> [String] {
    var recorded: [String] = []
    for commit in try await existingCommits(commits) {
      recorded += try await gitlinks(in: commit).map(\.commit)
    }
    return recorded
  }

  fileprivate func hasUnpushedCommits(besides known: Set<String>) async throws -> Bool {
    var candidates: [String] = []
    if try await succeeds("rev-parse", "--verify", "--quiet", "refs/stash") {
      candidates += try await self("log", "--walk-reflogs", "--format=%H", "refs/stash", "--")
        .split(separator: "\n").map(String.init)
    }
    let tagged = Set(
      try await self("for-each-ref", "--format=%(objectname) %(*objectname)", "refs/tags")
        .split(whereSeparator: \.isWhitespace).map(String.init))
    let history = try await self("log", "--walk-reflogs", "--format=%H %gs", "HEAD", "--")
    for entry in history.split(separator: "\n") {
      let words = entry.split(separator: " ").map(String.init)
      if words.dropFirst().starts(with: ["checkout:", "moving", "from"]) {
        guard words.count > 4, [40, 64].contains(words[4].utf8.count),
          words[4].allSatisfy(\.isHexDigit)
        else { continue }
        candidates.append(words[4])
      } else if tagged.contains(words[0]) {
        candidates.append(words[0])
      }
    }
    let present = Set(try await existingCommits(candidates + known))
    var revisions = ["HEAD", "--branches"]
    revisions += candidates.filter(present.contains)
    revisions.append("--not")
    revisions += known.filter(present.contains)
    revisions.append("--remotes")
    let input = revisions.map { $0 + "\n" }.joined()
    return try await !self("rev-list", "--max-count=1", "--stdin", input: input).isEmpty
  }
}
