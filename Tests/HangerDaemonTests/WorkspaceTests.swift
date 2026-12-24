import Foundation
import HangerCore
import Testing

@testable import HangerDaemon
@testable import HangerGit

// Many Git processes at once would slow down the tests that depend on time.
@Suite(.serialized) struct WorkspaceTests {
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
      #expect(workspace.directory == "\(workspace.path)/Sources")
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
      await #expect(throws: GitError.self) { try await fixture.send(branch: "a..b") }
      // Nothing is left behind by the one that failed.
      #expect(await fixture.manager.statuses { _ in false }.count == 2)
    }
  }

  private func borrow(_ fixture: Fixture) async throws -> Workspace {
    try await RepositorySnapshot.withSnapshot(of: fixture.source, git: fixture.git) { snapshot in
      try await fixture.manager.borrow(
        WorkspaceRequest(repository: snapshot.repository),
        from: try await snapshot.bundle(
          excluding: try await fixture.manager.tips(of: snapshot.repository)))
    }
  }

  @Test func buildsReuseACopy() async throws {
    try await withFixture { fixture in
      try fixture.write("edited", to: "b.txt")
      try fixture.write("new", to: "same.txt")
      try fixture.write("new", to: "gone.txt")
      let first = try await borrow(fixture)
      try fixture.write("product", to: "ignored/product", in: URL(filePath: first.path))
      try fixture.write("left over", to: "left over.txt", in: URL(filePath: first.path))
      try fixture.write("overwritten", to: "Sources/a.txt", in: URL(filePath: first.path))
      func modified(_ path: String) throws -> Date? {
        try FileManager.default.attributesOfItem(atPath: "\(first.path)/\(path)")[
          .modificationDate] as? Date
      }
      let unchanged = try ["b.txt", "same.txt", ".gitignore"].map(modified)
      await fixture.manager.giveBack(first)

      try FileManager.default.removeItem(at: fixture.source.appending(path: "gone.txt"))
      try fixture.write("newer", to: "newer.txt")
      try await fixture.git("add", "b.txt")
      try await fixture.git("commit", "--quiet", "-m", "Second")
      let second = try await borrow(fixture)
      #expect(second.id == first.id)
      #expect(fixture.read("Sources/a.txt", in: second) == "one")
      #expect(fixture.read("b.txt", in: second) == "edited")
      #expect(fixture.read("newer.txt", in: second) == "newer")
      #expect(fixture.read("gone.txt", in: second) == nil)
      #expect(fixture.read("left over.txt", in: second) == nil)
      // What makes the next build fast: its products, and files that do not look changed.
      #expect(fixture.read("ignored/product", in: second) == "product")
      #expect(try ["b.txt", "same.txt", ".gitignore"].map(modified) == unchanged)
      #expect(
        try await fixture.git(in: second)("rev-parse", "HEAD") == fixture.git("rev-parse", "HEAD"))

      // One that runs keeps its copy to itself.
      let third = try await borrow(fixture)
      #expect(third.id != second.id)
      await #expect(throws: WorkspaceError.self) { try await fixture.remove(second, force: true) }
      await fixture.manager.giveBack(second)
      await fixture.manager.giveBack(third)
      try fixture.write("not kept", to: "work.txt", in: URL(filePath: second.path))
      try await fixture.remove(second)
      #expect(!FileManager.default.fileExists(atPath: second.path))
    }
  }

  @Test func buildsGoOnWithoutACopyThatCannotBeReused() async throws {
    try await withFixture { fixture in
      let broken = try await borrow(fixture)
      let locked = URL(filePath: broken.path).appending(path: "locked")
      try fixture.write("x", to: "locked/file", in: URL(filePath: broken.path))
      func setPermissions(_ permissions: Int) throws {
        try FileManager.default.setAttributes(
          [.posixPermissions: permissions], ofItemAtPath: locked.path(percentEncoded: false))
      }
      try setPermissions(0o500)
      await fixture.manager.giveBack(broken)

      let other = try await borrow(fixture)
      #expect(other.id != broken.id)
      #expect(fixture.read("b.txt", in: other) == "two")
      // It still takes up space, so it stays listed until it can be removed.
      #expect(
        Set(await fixture.manager.statuses { _ in false }.map(\.workspace.id))
          == [broken.id, other.id])
      try setPermissions(0o700)
      try await fixture.remove(broken)
      #expect(!FileManager.default.fileExists(atPath: broken.path))
    }
  }

  @Test func givesOnlySchemesTheirOwnDerivedData() {
    func arguments(_ command: String...) -> [String] {
      PreparedCommand(command, in: "/copy", output: URL(filePath: "/out")).arguments
    }
    #expect(
      arguments("xcrun", "xcodebuild", "-scheme", "App", "test")
        == [
          "xcrun", "xcodebuild", "-derivedDataPath", "/out/DerivedData", "-scheme", "App", "test",
        ])
    // xcodebuild refuses the option without a scheme, and the others do not need it.
    for command in [
      ["xcodebuild", "-target", "App", "build"], ["xcodebuild", "-resolvePackageDependencies"],
      ["xcodebuild", "-scheme", "App", "-derivedDataPath", "mine"],
      ["xcodebuild", "-scheme", "App", "-showBuildSettings"], ["swift", "build"],
    ] {
      #expect(
        PreparedCommand(command, in: "/copy", output: URL(filePath: "/out")).arguments == command)
    }
  }

  @Test func sessionsAndBuildsDoNotShareCopies() async throws {
    try await withFixture { fixture in
      let (session, _) = try await fixture.send()
      let build = try await borrow(fixture)
      await fixture.manager.giveBack(build)
      #expect(build.id != session.id)
      #expect(
        try await fixture.manager.availableWorkspace(containing: session.path + "/Sub")?.id
          == session.id)
      #expect(try await fixture.manager.availableWorkspace(containing: "/tmp") == nil)
      await #expect(throws: WorkspaceError.self) {
        try await fixture.manager.availableWorkspace(containing: build.path)
      }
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
      let missing = try await RepositorySnapshot.withSnapshot(
        of: fixture.source, git: fixture.git
      ) { $0.missingPaths }
      #expect(missing == ["library"])
      let (workspace, _) = try await fixture.send()
      #expect(fixture.read(".gitmodules", in: workspace) != nil)
      #expect(fixture.read("library/b.txt", in: workspace) == nil)
      let copy = fixture.git(in: workspace)
      #expect(try await copy("status", "--porcelain").isEmpty)

      // Once filled in, work inside it counts too.
      try await copy(
        "-c", "protocol.file.allow=always", "submodule", "--quiet", "update", "--init")
      let nested = URL(filePath: workspace.path).appending(path: "library")
      try fixture.write("agent", to: "b.txt", in: nested)
      await #expect(throws: WorkspaceError.self) { try await fixture.remove(workspace) }
      try await fixture.git.at(nested)(
        "-c", "user.name=A", "-c", "user.email=a@example.com", "commit", "--quiet", "-am", "Work")
      try await fixture.git.at(nested)("checkout", "--quiet", "--detach", "HEAD^")
      await #expect(throws: WorkspaceError.self) { try await fixture.remove(workspace) }
      let work = try await fixture.git.at(nested)("rev-parse", "HEAD@{1}")

      // Pushing only the outer repository does not save the commit inside.
      try await fixture.git.at(nested)("checkout", "--quiet", work)
      try await copy(
        "-c", "user.name=A", "-c", "user.email=a@example.com", "commit", "--quiet", "-am", "Bump")
      try await copy("update-ref", "refs/remotes/origin/bump", "HEAD")
      await #expect(throws: WorkspaceError.self) { try await fixture.remove(workspace) }

      // Git keeps a submodule's commits after its files are gone.
      try await copy("submodule", "--quiet", "deinit", "--force", "library")
      await #expect(throws: WorkspaceError.self) { try await fixture.remove(workspace) }
      let store = URL(filePath: workspace.path).appending(path: ".git/modules/library/refs/remotes")
      try fixture.write(work + "\n", to: "origin/work", in: store)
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

  @Test(arguments: [
    ["checkout --quiet -b topic", "commit --quiet --all -m Work", "checkout --quiet -"],
    ["checkout --quiet --detach", "commit --quiet --all -m Work", "checkout --quiet -"],
    ["stash --quiet"],
    ["commit --quiet --all -m Work", "tag saved", "reset --quiet --hard HEAD^"],
    ["commit --quiet --all -m Work", "tag -a -m Saved saved", "reset --quiet --hard HEAD^"],
  ])
  func keepsWorkThatIsOutOfSight(_ commands: [String]) async throws {
    try await withFixture { fixture in
      let (workspace, _) = try await fixture.send()
      let copy = fixture.git(in: workspace)
      try await copy("config", "user.name", "Agent")
      try await copy("config", "user.email", "agent@example.com")
      try fixture.write("agent", to: "b.txt", in: URL(filePath: workspace.path))
      for command in commands { try await copy.run(command.split(separator: " ").map(String.init)) }
      #expect(try await copy("status", "--porcelain").isEmpty)
      await #expect(throws: WorkspaceError.self) { try await fixture.remove(workspace) }
    }
  }

  @Test(arguments: ["--assume-unchanged", "--skip-worktree"])
  func keepsChangesGitWasToldToIgnore(_ flag: String) async throws {
    try await withFixture { fixture in
      let (workspace, _) = try await fixture.send()
      let copy = fixture.git(in: workspace)
      try await copy("update-index", flag, "b.txt")
      try fixture.write("agent", to: "b.txt", in: URL(filePath: workspace.path))
      #expect(try await copy("status", "--porcelain").isEmpty)
      await #expect(throws: WorkspaceError.self) { try await fixture.remove(workspace) }
      try fixture.write("two", to: "b.txt", in: URL(filePath: workspace.path))
      try await fixture.remove(workspace)
    }
  }

  private func commit(_ text: String, amending: Bool = false, in copy: Git) async throws {
    try Data(text.utf8).write(to: copy.directory.appending(path: "b.txt"))
    try await copy.run(
      ["-c", "user.name=A", "-c", "user.email=a@example.com", "commit", "--quiet", "--all"]
        + ["-m", text] + (amending ? ["--amend"] : []))
  }

  @Test func letsGoOfPushedWorkThatWasRewritten() async throws {
    try await withFixture { fixture in
      let origin = fixture.root.appending(path: "origin.git").path(percentEncoded: false)
      try await fixture.git("clone", "--quiet", "--bare", ".", origin)
      let (workspace, _) = try await fixture.send()
      let copy = fixture.git(in: workspace)
      try await copy("remote", "add", "origin", origin)
      try await commit("draft", in: copy)
      try await commit("final", amending: true, in: copy)
      await #expect(throws: WorkspaceError.self) { try await fixture.remove(workspace) }
      try await copy("push", "--quiet", "origin", "HEAD")
      try await fixture.remove(workspace)
    }
  }

  @Test func ignoresTagsThatWereFetched() async throws {
    try await withFixture { fixture in
      try await fixture.git("checkout", "--quiet", "--detach")
      try await commit("release", in: fixture.git)
      try await fixture.git("tag", "v1")
      try await fixture.git("checkout", "--quiet", "main")
      let (workspace, _) = try await fixture.send()
      try await fixture.git(in: workspace)(
        "fetch", "--quiet", fixture.source.path(percentEncoded: false), "--tags")
      try await fixture.remove(workspace)
    }
  }

  @Test func letsGoOfAnUntouchedCopyWithOtherRepositoriesInside() async throws {
    try await withFixture { fixture in
      let nested = fixture.source.appending(path: "nested", directoryHint: .isDirectory)
      try await fixture.git("clone", "--quiet", ".", nested.path(percentEncoded: false))
      try fixture.write("edited", to: "b.txt")
      let (workspace, _) = try await fixture.send()
      try await fixture.remove(workspace)
    }
  }

  @Test(arguments: ["side", "-side"])
  func keepsAWorkspaceThatAWorktreeOutsideDependsOn(_ name: String) async throws {
    try await withFixture { fixture in
      let (workspace, _) = try await fixture.send()
      try await fixture.git(in: workspace)(
        "worktree", "add", "--quiet", "-b", "side",
        name == "side" ? "../side" : workspace.path + name)
      await #expect(throws: WorkspaceError.self) { try await fixture.remove(workspace) }
    }
  }

  @Test func keepsWorkOnAnUnbornBranch() async throws {
    try await withFixture { fixture in
      let (workspace, _) = try await fixture.send()
      try await fixture.git(in: workspace)("switch", "--quiet", "--orphan", "fresh")
      await #expect(throws: WorkspaceError.self) { try await fixture.remove(workspace) }
    }
  }

  @Test func keepsWorkInLinkedWorktrees() async throws {
    try await withFixture { fixture in
      let (workspace, _) = try await fixture.send()
      let copy = fixture.git(in: workspace)
      try await copy("worktree", "add", "--quiet", "-b", "other", "ignored/other")
      #expect(try await copy("status", "--porcelain").isEmpty)
      let other = URL(filePath: workspace.path).appending(path: "ignored/other")
      try fixture.write("agent", to: "b.txt", in: other)
      await #expect(throws: WorkspaceError.self) { try await fixture.remove(workspace) }
      try fixture.write("two", to: "b.txt", in: other)
      try await fixture.remove(workspace)
    }
  }

  @Test func keepsAWorkspaceThatWasMovedAway() async throws {
    try await withFixture { fixture in
      try fixture.write("changed", to: "b.txt")
      let (workspace, _) = try await fixture.send()
      let moved = fixture.root.appending(path: "moved", directoryHint: .isDirectory)
      let copy = fixture.git.at(moved)
      try FileManager.default.moveItem(at: URL(filePath: workspace.path), to: moved)
      try await copy("add", "--all")
      try await copy("-c", "user.name=A", "-c", "user.email=a@example.com", "commit", "-qm", "Work")
      try await fixture.remove(workspace)
      #expect(try await copy("log", "--format=%s") == "Work\nFirst")
    }
  }

  @Test func sharedHistorySurvivesCleaningUp() async throws {
    try await withFixture { fixture in
      try fixture.write("changed", to: "b.txt")
      let (first, _) = try await fixture.send()
      let (second, _) = try await fixture.send()
      let copy = fixture.git(in: second)
      try await fixture.remove(first)
      let mirrors = try FileManager.default.contentsOfDirectory(
        at: fixture.paths.repositories, includingPropertiesForKeys: nil)
      #expect(mirrors.count == 1)
      for mirror in mirrors { try await fixture.git.at(mirror)("gc", "--quiet") }
      try await copy("add", "--all")
      try await copy("-c", "user.name=A", "-c", "user.email=a@example.com", "commit", "-qm", "Work")
      try await copy("fsck", "--connectivity-only")
    }
  }

  @Test func refusesSessionsWhileRemoving() async throws {
    try await withFixture { fixture in
      let (workspace, _) = try await fixture.send()
      let manager = fixture.manager
      await #expect(throws: WorkspaceError.self) {
        try await manager.remove(workspace.id, force: true) { _ in
          do {
            _ = try await manager.availableWorkspace(containing: workspace.directory)
            return false
          } catch {
            return true
          }
        }
      }
      #expect(try await manager.availableWorkspace(containing: workspace.directory) == workspace)
    }
  }

  @Test func leavesASplitIndexAlone() async throws {
    try await withFixture { fixture in
      try await fixture.git("update-index", "--split-index")
      try fixture.write("changed", to: "b.txt")
      let directory = fixture.source.appending(path: ".git").path(percentEncoded: false)
      let before = try FileManager.default.subpathsOfDirectory(atPath: directory).sorted()
      let (workspace, _) = try await fixture.send()
      #expect(fixture.read("b.txt", in: workspace) == "changed")
      #expect(try FileManager.default.subpathsOfDirectory(atPath: directory).sorted() == before)
    }
  }

  @Test func keepsWorkThatIsOnlyStaged() async throws {
    try await withFixture { fixture in
      let (workspace, _) = try await fixture.send()
      let directory = URL(filePath: workspace.path)
      try fixture.write("staged", to: "b.txt", in: directory)
      try await fixture.git(in: workspace)("add", "b.txt")
      try fixture.write("two", to: "b.txt", in: directory)
      await #expect(throws: WorkspaceError.self) { try await fixture.remove(workspace) }
      try await fixture.git(in: workspace)("reset", "--quiet")
      try await fixture.remove(workspace)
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

  @Test func recognizesItsDirectoryByOtherNames() async throws {
    try await withFixture { fixture in
      let (workspace, _) = try await fixture.send()
      let alias = fixture.root.appending(path: "alias").path(percentEncoded: false)
      try FileManager.default.createSymbolicLink(
        atPath: alias, withDestinationPath: workspace.path)
      #expect(workspace.contains(alias))
      #expect(workspace.contains(alias + "/Sources"))
      #expect(workspace.contains(workspace.path.replacing("My-App", with: "my-app")))
      #expect(!workspace.contains(workspace.path + "-side"))
      #expect(!workspace.contains(fixture.root.path(percentEncoded: false)))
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
      try await fixture.git("config", "remote.origin.promisor", "true")
      await #expect {
        try await RepositorySnapshot.withSnapshot(of: fixture.source, git: fixture.git) { _ in }
      } throws: {
        "\($0)".contains("partial clone")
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
