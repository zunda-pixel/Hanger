import AppKit
import HangerClient
import HangerCore
import HangerGit
import HangerLauncher
import Synchronization
import Testing

@testable import HangerUI

@MainActor
@Suite(.timeLimit(.minutes(1))) struct NewSessionTests {
  private struct Failure: Error, CustomStringConvertible { let description = "No room." }

  private let folder = URL(filePath: "/src/my app/", directoryHint: .isDirectory)

  private func host(
    _ id: String?,
    isReachable: Bool = true
  ) -> HostSummary {
    HostSummary(
      HostResources(
        host: id.map {
          PairedHost(id: $0, name: $0.capitalized, address: HostAddress(name: "127.0.0.1"))
        }, isReachable: isReachable, resources: nil))
  }

  private func sheet(
    _ draft: SessionDraft = SessionDraft(),
    hosts: [HostSummary],
    start: @escaping NewSessionViewController.Start = { _, _, _ in throw Failure() },
    onStart: @escaping (StartedSession, SessionDraft, [String]) -> Void = { _, _, _ in },
    onLeftover: @escaping (LeftoverError) -> Void = { _ in }
  ) -> NewSessionViewController {
    let sheet = NewSessionViewController(
      draft: draft, hosts: hosts, start: start, onStart: onStart, onLeftover: onLeftover)
    sheet.loadViewIfNeeded()
    return sheet
  }

  private func choose(
    _ title: String,
    in button: NSPopUpButton
  ) {
    button.selectItem(withTitle: title)
    button.sendAction(button.action, to: button.target)
  }

  private func wait(
    _ comment: Comment,
    until condition: () -> Bool
  ) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition(), .now < deadline { try await Task.sleep(for: .milliseconds(1)) }
    #expect(condition(), comment)
  }

  @Test func copiesTheRepositoryUnlessItRunsHere() {
    let sheet = sheet(hosts: [host(nil), host("studio")])
    #expect(!sheet.draft.usesCopy)
    #expect(!sheet.branchField.isEnabled)

    choose("Studio", in: sheet.placeButton)
    #expect(sheet.draft.place == .paired(id: "studio", name: "Studio"))
    #expect(sheet.copyButton.state == .on)
    #expect(sheet.branchField.isEnabled)

    sheet.copyButton.performClick(nil)
    #expect(!sheet.draft.usesCopy)
    #expect(sheet.view.visibleTexts.contains { $0.hasSuffix("the same path on Studio.") })

    // Another choice does not bring the copy back.
    choose("Codex", in: sheet.agentButton)
    #expect(sheet.draft.agent == .codex)
    #expect(!sheet.draft.usesCopy)
  }

  @Test func offersOnlyMacsThatCanBeReached() {
    let button = sheet(hosts: [host(nil), host("studio", isReachable: false)]).placeButton
    #expect(
      button.itemTitles == ["The Mac with the Most Room", "This Mac", "Studio (Offline)"])
    #expect(button.itemArray.map(\.isEnabled) == [true, true, false])
    #expect(button.titleOfSelectedItem == "This Mac")
    #expect(sheet(hosts: [host(nil)]).placeButton.itemTitles == ["This Mac"])
  }

  @Test func fitsALongPath() {
    let sheet = sheet(hosts: [host(nil)])
    sheet.view.layoutSubtreeIfNeeded()
    let width = sheet.view.fittingSize.width
    sheet.choose(URL(filePath: "/src/" + String(repeating: "folder/", count: 40)))
    sheet.view.setFrameSize(sheet.view.fittingSize)
    sheet.view.layoutSubtreeIfNeeded()
    #expect(sheet.view.frame.width == width)
    for button in [sheet.folderButton, sheet.startButton] {
      #expect(
        sheet.view.bounds.insetBy(dx: 16, dy: 0).contains(
          button.convert(button.bounds, to: sheet.view)))
    }
  }

  @Test func keepsWhatWasEnteredAfterAFailure() async throws {
    let attempts = Mutex<[SessionDraft]>([])
    let session = StartedSession(id: UUID(), hostID: "studio")
    var started: (StartedSession, [String])?
    let sheet = sheet(hosts: [host(nil), host("studio")]) { draft, _, onEvent in
      attempts.withLock { $0.append(draft) }
      if attempts.withLock({ $0.count }) == 1 { throw Failure() }
      onEvent(.leavingOut(paths: ["vendor/lib"]))
      return session
    } onStart: {
      started = ($0, $2)
    }
    #expect(!sheet.startButton.isEnabled)
    sheet.choose(folder)
    #expect(sheet.view.visibleTexts.contains("/src/my app"))
    choose("Studio", in: sheet.placeButton)
    sheet.branchField.stringValue = "fix"

    sheet.startButton.performClick(nil)
    #expect(!sheet.startButton.isEnabled)
    #expect(!sheet.placeButton.isEnabled)
    try await wait("failure") { sheet.startButton.isEnabled }
    #expect(sheet.view.visibleTexts.contains("No room."))
    #expect(sheet.branchField.stringValue == "fix")

    sheet.startButton.performClick(nil)
    try await wait("start") { started != nil }
    #expect(started?.0 == session)
    #expect(started?.1 == ["vendor/lib"])
    #expect(attempts.withLock { $0.map(\.branch) } == ["fix", "fix"])
  }

  @Test func cancellingStopsTheStart() async throws {
    let isCancelled = Mutex(false)
    let isStarted = Mutex(false)
    var started = false
    let sheet = sheet(hosts: [host(nil)]) { _, _, _ in
      isStarted.withLock { $0 = true }
      do {
        try await Task.sleep(for: .seconds(60))
      } catch {
        isCancelled.withLock { $0 = true }
      }
      return StartedSession(id: UUID(), hostID: nil)
    } onStart: { _, _, _ in
      started = true
    }
    sheet.choose(folder)
    sheet.startButton.performClick(nil)
    try await wait("start") { isStarted.withLock { $0 } }
    sheet.cancelButton.performClick(nil)
    try await wait("cancellation") { isCancelled.withLock { $0 } }
    try await Task.sleep(for: .milliseconds(50))
    #expect(!started)
  }

  @Test(arguments: [true, false])
  func eitherOpensOrCancels(cancelsFirst: Bool) async throws {
    let session = StartedSession(id: UUID(), hostID: nil)
    let (gate, opener) = AsyncStream.makeStream(of: Void.self)
    let accepted = Mutex<Bool?>(nil)
    var started: StartedSession?
    let sheet = sheet(hosts: [host(nil)]) { _, accept, _ in
      if !cancelsFirst {
        let answer = await accept()
        accepted.withLock { $0 = answer }
      }
      await Task { for await _ in gate { break } }.value
      if cancelsFirst {
        let answer = await accept()
        accepted.withLock { $0 = answer }
      }
      return session
    } onStart: { new, _, _ in
      started = new
    }
    sheet.choose(folder)
    sheet.startButton.performClick(nil)
    if !cancelsFirst { try await wait("acceptance") { accepted.withLock { $0 } != nil } }
    sheet.cancelButton.performClick(nil)
    opener.yield()
    try await wait("an answer") { accepted.withLock { $0 } != nil }
    if cancelsFirst {
      try await Task.sleep(for: .milliseconds(50))
    } else {
      try await wait("start") { started != nil }
    }
    #expect(accepted.withLock { $0 } == !cancelsFirst)
    #expect(started == (cancelsFirst ? nil : session))
  }

  /// A stand-in for the agent and a repository.
  private func prepare(
    _ test: TestDaemon,
    script: String = "sleep 60"
  ) async throws -> (source: URL, git: Git) {
    let agent = test.tools.appending(path: "claude")
    try Data("#!/bin/sh\n\(script)\n".utf8).write(to: agent)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: agent.path(percentEncoded: false))
    let source = test.root.appending(path: "source", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    let git = Git(directory: source, environment: test.environment)
    try await git("init", "--quiet")
    try await git(
      "-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "--quiet",
      "--allow-empty", "-m", "First")
    return (source, git)
  }

  @Test func startsInTheFolderOrInACopy() async throws {
    try await withDaemon { client, test in
      let (source, _) = try await prepare(test)
      try Data("new".utf8).write(to: source.appending(path: "new.txt"))

      var draft = SessionDraft()
      draft.folder = source
      let direct = try await draft.start(on: client, environment: test.environment) { _ in }
      draft.place = .automatic
      draft.branch = " fix "
      let copied = try await draft.start(on: client, environment: test.environment) { _ in }
      #expect(copied.hostID == nil)

      let sessions = try await client.sessions()
      let workspace = try #require(try await client.workspaces().first?.workspace)
      #expect(workspace.branch == "fix")
      #expect(
        FileManager.default.fileExists(atPath: workspace.path + "/new.txt"))
      #expect(sessions.first { $0.id == direct.id }?.workingDirectory == source.directoryPath)
      #expect(sessions.first { $0.id == copied.id }?.workingDirectory == workspace.path)
      // A copy lives in a folder named after its ID, which means nothing to the user.
      #expect(sessions.map { SessionSummary($0, on: nil).title } == ["source", "source"])
      // A folder inside a copy keeps its own name, as it does without a copy.
      let folder = workspace.path + "/Sub"
      try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
      let inside = try await client.createSession(
        SessionRequest(agent: .claude, workingDirectory: folder))
      #expect(SessionSummary(inside, on: nil).title == "Sub")
      _ = try await client.stopSession(inside.id)
      for session in sessions { _ = try await client.stopSession(session.id) }

      // The system refuses arguments this long. A copy without a session would only take up space.
      let request = SessionRequest(
        agent: .claude, workingDirectory: "",
        arguments: [String(repeating: "x", count: 2 << 20)])
      await #expect(throws: DaemonClientError.self) {
        try await client.startSession(
          request, inCopyOf: source, branch: nil, environment: test.environment
        ) { _ in }
      }
      #expect(try await client.workspaces().count == 1)
    }
  }

  @Test func leavesNothingBehindWhenCancelled() async throws {
    try await withDaemon { client, test in
      let (source, _) = try await prepare(test)
      for number in 0..<400 {
        try Data("\(number)".utf8).write(to: source.appending(path: "\(number).txt"))
      }
      var draft = SessionDraft()
      draft.folder = source
      for usesCopy in [false, true] {
        draft.usesCopy = usesCopy
        await #expect(throws: CancellationError.self) {
          try await draft.start(on: client, environment: test.environment, accept: { false }) { _ in
          }
        }
        for delay in [0, 1, 5, 20, 50, 100, 200] {
          let (sending, continuation) = AsyncStream.makeStream(of: Void.self)
          let start = Task { [draft] in
            if !usesCopy { continuation.yield() }
            return try await draft.start(on: client, environment: test.environment) {
              if case .sending = $0 { continuation.yield() }
            }
          }
          for await _ in sending { break }
          try await Task.sleep(for: .milliseconds(delay))
          start.cancel()
          if let session = try? await start.value {
            // It was too late to cancel.
            _ = try await client.stopSession(session.id)
            for copy in try await client.workspaces() {
              _ = try await client.removeWorkspace(copy.workspace.id)
            }
          }
          #expect(try await client.sessions().allSatisfy { !$0.state.isAlive }, "\(delay) ms")
          #expect(try await client.workspaces().isEmpty, "\(delay) ms")
        }
      }
    }
  }

  @Test func tellsWhereACopyWithChangesWasKept() async throws {
    try await withDaemon { client, test in
      let (source, _) = try await prepare(
        test, script: "echo work > work.txt; touch ../../../written; sleep 60")
      let written = test.root.appending(path: "written").path(percentEncoded: false)
      var draft = SessionDraft()
      draft.folder = source
      draft.usesCopy = true
      let error = await #expect(throws: LeftoverError.self) {
        try await draft.start(
          on: client, environment: test.environment,
          accept: {
            while !FileManager.default.fileExists(atPath: written) {
              try? await Task.sleep(for: .milliseconds(5))
            }
            return false
          }
        ) { _ in }
      }
      let copy = try #require(try await client.workspaces().first?.workspace)
      #expect(error?.description.contains(copy.path) == true)
      #expect(FileManager.default.fileExists(atPath: copy.path + "/work.txt"))
      #expect(try await client.sessions().allSatisfy { !$0.state.isAlive })
    }
  }

  @Test func reportsLeftoversEvenAfterTheSheetIsGone() async throws {
    let (gate, opener) = AsyncStream.makeStream(of: Void.self)
    let leftover = LeftoverError(description: "The copy was not removed.")
    var reported: LeftoverError?
    var sheet: NewSessionViewController? = sheet(hosts: [host(nil)]) { _, _, _ in
      await Task { for await _ in gate { break } }.value
      throw leftover
    } onLeftover: {
      reported = $0
    }
    sheet?.choose(folder)
    sheet?.startButton.performClick(nil)
    sheet?.cancelButton.performClick(nil)
    sheet = nil
    opener.yield()
    try await wait("the report") { reported != nil }
    #expect(reported == leftover)
  }

  @Test func opensTheNewSession() async throws {
    let old = Session(agent: .claude, workingDirectory: "/src/app")
    let new = Session(agent: .codex, workingDirectory: "/src/site")
    let resources = HostResources(host: nil, resources: nil)
    let monitor = HostMonitor { [HostOverview(resources: resources, sessions: [old, new])] }
    let controller = MainWindowController(
      monitor: monitor, client: DaemonClient(paths: HangerPaths(root: URL(filePath: "/tmp/none"))))
    // The list may already have the session by the time the sheet closes.
    await monitor.refresh()
    controller.show(monitor.state)
    await controller.open(StartedSession(id: new.id, hostID: nil))
    #expect(controller.window?.title == "site")
  }

  @Test func waitsForTheNewSessionToBeListed() async throws {
    let old = Session(agent: .claude, workingDirectory: "/src/app")
    let new = Session(agent: .codex, workingDirectory: "/src/site")
    let listed = Mutex([old])
    let monitor = HostMonitor {
      [
        HostOverview(
          resources: HostResources(host: nil, resources: nil), sessions: listed.withLock { $0 })
      ]
    }
    let controller = MainWindowController(
      monitor: monitor, client: DaemonClient(paths: HangerPaths(root: URL(filePath: "/tmp/none"))))
    await controller.open(StartedSession(id: old.id, hostID: nil))
    #expect(controller.window?.title == "app")
    let focused = controller.window?.firstResponder
    #expect(focused !== controller.window)

    // Typing must not reach the session that was open before.
    await controller.open(StartedSession(id: new.id, hostID: nil))
    #expect(controller.window?.firstResponder !== focused)

    listed.withLock { $0.append(new) }
    await monitor.refresh()
    controller.show(monitor.state)
    #expect(controller.window?.title == "site")
  }

  @Test func ignoresAnAnswerThatIsOlderThanTheLast() async throws {
    let (gate, opener) = AsyncStream.makeStream(of: Void.self)
    let count = Mutex(0)
    let session = Session(agent: .claude, workingDirectory: "/src/app")
    let monitor = HostMonitor {
      let isFirst = count.withLock {
        $0 += 1
        return $0 == 1
      }
      if isFirst { for await _ in gate { break } }
      return [
        HostOverview(
          resources: HostResources(host: nil, resources: nil), sessions: isFirst ? [] : [session])
      ]
    }
    let slow = Task { await monitor.refresh() }
    try await wait("the first read") { count.withLock { $0 } == 1 }
    await monitor.refresh()
    opener.yield()
    await slow.value
    #expect(monitor.hosts.first?.sessions == [session])
  }
}
