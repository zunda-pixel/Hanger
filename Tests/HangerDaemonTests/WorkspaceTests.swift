import Foundation
import HangerCore
import Testing

@testable import HangerDaemon
@testable import HangerGit

@Suite struct WorkspaceTests {
  private struct Fixture {
    let root: URL
    let git: Git
    let manager: WorkspaceManager
    var paths: HangerPaths { HangerPaths(root: root.appending(path: "far")) }
    var source: URL { root.appending(path: "My App", directoryHint: .isDirectory) }

    init(format: String) async throws {
      root = URL(filePath: "/private/tmp/hanger-ws-\(UUID().uuidString.prefix(8))")
      // An empty HOME keeps the developer's Git settings out of the tests.
      let environment = ["HOME": root.path(percentEncoded: false), "PATH": "/usr/bin:/bin"]
      let paths = HangerPaths(root: root.appending(path: "far"))
      let source = root.appending(path: "My App", directoryHint: .isDirectory)
      for url in [paths.root, source.appending(path: "Sources")] {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
      }
      git = Git(directory: source, environment: environment)
      manager = WorkspaceManager(paths: paths, environment: environment)
      try await git("init", "--quiet", "--initial-branch=main", "--object-format=\(format)")
      try await git("config", "user.name", "Test")
      try await git("config", "user.email", "test@example.com")
      try write("one", to: "Sources/a.txt")
      try write("two", to: "b.txt")
      try write("ignored/\n", to: ".gitignore")
      try await git("add", "--all")
      try await git("commit", "--quiet", "-m", "First")
    }

    func write(_ text: String, to path: String, in directory: URL? = nil) throws {
      let url = (directory ?? source).appending(path: path)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(text.utf8).write(to: url)
    }

    func read(_ path: String, in workspace: Workspace) -> String? {
      try? String(contentsOf: URL(filePath: workspace.path).appending(path: path), encoding: .utf8)
    }

    func git(in workspace: Workspace) -> Git {
      git.at(URL(filePath: workspace.path, directoryHint: .isDirectory))
    }

    func send(
      from directory: String = "", branch: String? = nil
    ) async throws -> (Workspace, bundleSize: Int) {
      try await RepositorySnapshot.withSnapshot(
        of: source.appending(path: directory, directoryHint: .isDirectory), git: git
      ) { snapshot in
        let bundle = try await snapshot.bundle(
          excluding: try await manager.tips(of: snapshot.repository))
        let size = try Data(contentsOf: bundle).count
        let request = WorkspaceRequest(
          repository: snapshot.repository, branch: branch, subdirectory: snapshot.subdirectory)
        return (try await manager.create(request, from: bundle), size)
      }
    }

    func remove(_ workspace: Workspace, force: Bool = false) async throws {
      _ = try await manager.remove(workspace.id, force: force) { _ in false }
    }
  }

  private func withFixture(
    format: String = "sha1",
    _ body: (Fixture) async throws -> Void
  ) async throws {
    let fixture = try await Fixture(format: format)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try await body(fixture)
  }

  @Test func bringsUncommittedChangesAlong() async throws {
    try await withFixture { fixture in
      try fixture.write("one, edited", to: "Sources/a.txt")
      try fixture.write("staged", to: "staged.txt")
      try await fixture.git("add", "staged.txt")
      try fixture.write("new", to: "dir/new file.txt")
      try fixture.write("secret", to: "ignored/secret.txt")
      try FileManager.default.removeItem(at: fixture.source.appending(path: "b.txt"))
      let status = try await fixture.git("status", "--porcelain")
      let objects = try await fixture.git("count-objects", "-v")

      let (workspace, _) = try await fixture.send(from: "Sources")
      #expect(fixture.read("Sources/a.txt", in: workspace) == "one, edited")
      #expect(fixture.read("staged.txt", in: workspace) == "staged")
      #expect(fixture.read("dir/new file.txt", in: workspace) == "new")
      #expect(fixture.read("ignored/secret.txt", in: workspace) == nil)
      #expect(fixture.read("b.txt", in: workspace) == nil)

      // Still uncommitted there, on top of the same commit.
      let copy = fixture.git(in: workspace)
      #expect(try await copy("rev-parse", "HEAD") == fixture.git("rev-parse", "HEAD"))
      #expect(try await copy("branch", "--show-current") == "hanger/\(workspace.id)")
      #expect(
        try await copy("status", "--porcelain")
          == " M Sources/a.txt\n D b.txt\n?? dir/\n?? staged.txt")

      // The repository it came from is untouched, its index and objects included.
      #expect(try await fixture.git("status", "--porcelain") == status)
      #expect(try await fixture.git("count-objects", "-v") == objects)
    }
  }

  @Test func sendsOnlyWhatIsMissing() async throws {
    try await withFixture { fixture in
      let noise = Data((0..<500_000).map { _ in UInt8.random(in: 0...255) })
      try noise.write(to: fixture.source.appending(path: "large.bin"))
      try await fixture.git("add", "--all")
      try await fixture.git("commit", "--quiet", "-m", "Large")
      let (first, firstSize) = try await fixture.send()
      try fixture.write("changed", to: "b.txt")
      let (second, secondSize) = try await fixture.send(branch: "feature/x")
      #expect(firstSize > 500_000)
      #expect(secondSize < 5_000)
      #expect(fixture.read("b.txt", in: first) == "two")
      #expect(fixture.read("b.txt", in: second) == "changed")
      #expect(second.branch == "feature/x")
      await #expect(throws: WorkspaceError.self) { try await fixture.send(branch: "feature/x") }
      // Nothing is left behind by the one that failed.
      #expect(await fixture.manager.statuses { _ in false }.count == 2)
    }
  }

  @Test func sendsSHA256Repositories() async throws {
    try await withFixture(format: "sha256") { fixture in
      try fixture.write("changed", to: "b.txt")
      let (workspace, _) = try await fixture.send()
      #expect(fixture.read("b.txt", in: workspace) == "changed")
      try await fixture.remove(workspace)
    }
  }

  @Test func leavesSubmodulesEmpty() async throws {
    try await withFixture { fixture in
      let library = fixture.root.appending(path: "library", directoryHint: .isDirectory)
      let path = library.path(percentEncoded: false)
      try await fixture.git("clone", "--quiet", fixture.source.path(percentEncoded: false), path)
      try await fixture.git(
        "-c", "protocol.file.allow=always", "submodule", "--quiet", "add", path, "library")
      try await fixture.git("commit", "--quiet", "-m", "Add library")
      let (workspace, _) = try await fixture.send()
      #expect(fixture.read(".gitmodules", in: workspace) != nil)
      #expect(fixture.read("library/b.txt", in: workspace) == nil)
      #expect(try await fixture.git(in: workspace)("status", "--porcelain").isEmpty)
      try await fixture.remove(workspace)
    }
  }

  @Test func sendsInParallel() async throws {
    try await withFixture { fixture in
      let ids = try await withThrowingTaskGroup { group in
        for _ in 0..<4 { group.addTask { try await fixture.send().0.id } }
        return try await group.reduce(into: Set<String>()) { $0.insert($1) }
      }
      #expect(ids.count == 4)
    }
  }

  @Test func keepsWorkThatIsSavedNowhereElse() async throws {
    try await withFixture { fixture in
      try fixture.write("mine", to: "b.txt")
      // Changes that came from the other Mac are not lost by deleting the copy.
      let (untouched, _) = try await fixture.send()
      try await fixture.remove(untouched)
      #expect(!FileManager.default.fileExists(atPath: untouched.path))

      let (edited, _) = try await fixture.send()
      try fixture.write("agent", to: "new.txt", in: URL(filePath: edited.path))
      await #expect(throws: WorkspaceError.self) { try await fixture.remove(edited) }

      let git = fixture.git(in: edited)
      try await git("add", "--all")
      try await git("-c", "user.name=A", "-c", "user.email=a@example.com", "commit", "-qm", "Work")
      await #expect(throws: WorkspaceError.self) { try await fixture.remove(edited) }

      // Leaving the branch does not hide its commits.
      try await git("checkout", "--quiet", "--detach", "HEAD^")
      await #expect(throws: WorkspaceError.self) { try await fixture.remove(edited) }
      try await git("checkout", "--quiet", edited.branch)

      try await git("update-ref", "refs/remotes/origin/work", "HEAD")
      try await fixture.remove(edited)

      let (forced, _) = try await fixture.send()
      try fixture.write("agent", to: "new.txt", in: URL(filePath: forced.path))
      try await fixture.remove(forced, force: true)
      #expect(await fixture.manager.statuses { _ in false }.isEmpty)
    }
  }

  @Test func doesNotRemoveOneInUse() async throws {
    try await withFixture { fixture in
      let (workspace, _) = try await fixture.send()
      await #expect(throws: WorkspaceError.self) {
        try await fixture.manager.remove(workspace.id, force: true) { _ in true }
      }
      #expect(FileManager.default.fileExists(atPath: workspace.path))
    }
  }

  @Test func remembersWorkspacesAcrossRestarts() async throws {
    try await withFixture { fixture in
      let (workspace, _) = try await fixture.send()
      let reopened = WorkspaceManager(paths: fixture.paths)
      try await reopened.open()
      let statuses = await reopened.statuses { $0.id == workspace.id }
      #expect(statuses.map(\.workspace.id) == [workspace.id])
      #expect(statuses.first?.isInUse == true)
      #expect((statuses.first?.byteCount ?? 0) > 0)
    }
  }

  @Test func explainsWhatCannotBeSent() async throws {
    try await withFixture { fixture in
      await #expect(throws: GitError.self) {
        try await RepositorySnapshot.withSnapshot(of: fixture.root, git: fixture.git) { _ in }
      }
      let empty = fixture.root.appending(path: "empty", directoryHint: .isDirectory)
      try await fixture.git("init", "--quiet", empty.path(percentEncoded: false))
      await #expect(throws: GitError.self) {
        try await RepositorySnapshot.withSnapshot(of: empty, git: fixture.git) { _ in }
      }
    }
  }

  @Test(arguments: [
    ("https://me:token@example.com/a.git", "https://example.com/a.git"),
    ("ssh://git@example.com/a.git", "ssh://git@example.com/a.git"),
    ("git@example.com:a/b.git", "git@example.com:a/b.git"),
    ("/Users/me/a.git", nil), ("../a", nil), ("file:///a", nil), ("./a:b", nil),
  ])
  func sharesOnlyUsableAddresses(url: String, shared: String?) {
    #expect(RepositorySnapshot.shareableURL(url) == shared)
  }

  @Test(arguments: [("My App", "My-App"), ("..", "repository"), ("../x", "-x"), ("日本語", "日本語")])
  func namesDirectoriesSafely(name: String, directory: String) {
    #expect(WorkspaceManager.directoryName(for: name) == directory)
  }
}
