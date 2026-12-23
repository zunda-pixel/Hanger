import AppKit
import HangerClient
import HangerCore
import SwiftTerm
import Testing

@testable import HangerDaemon
@testable import HangerUI

/// Shows sessions of a real daemon, with `/bin/sh` standing in for the agent.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct SessionViewTests {
  private struct NoSimulators: SimulatorControl {
    func devices() async throws -> [SimulatorDevice] { [] }
    func boot(_ id: String) async throws {}
    func shutDown(_ id: String) async throws {}
  }

  private func withDaemon(_ body: (DaemonClient) async throws -> Void) async throws {
    let root = URL(filePath: "/tmp/hanger-ui-\(UUID().uuidString.prefix(8))")
    defer { try? FileManager.default.removeItem(at: root) }
    let home = root.appending(path: "home").path(percentEncoded: false)
    try FileManager.default.createDirectory(
      atPath: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let paths = HangerPaths(root: root)
    let server = DaemonServer(
      paths: paths,
      manager: SessionManager(
        environment: [
          "SHELL": "/bin/zsh", "HOME": home, "ZDOTDIR": home, "PATH": "/usr/bin:/bin",
        ],
        stopGracePeriod: .seconds(1)),
      simulators: SimulatorPool(control: NoSimulators()),
      peers: PeerService(
        paths: paths, name: "test", port: 0, invitationLifetime: 60, usesBonjour: false))
    let (ready, continuation) = AsyncStream.makeStream(of: Void.self)
    let task = Task {
      defer { continuation.finish() }
      try await server.run { continuation.yield() }
    }
    for await _ in ready { break }
    let result: Result<Void, any Error>
    do {
      result = .success(try await body(DaemonClient(paths: paths)))
    } catch {
      result = .failure(error)
    }
    task.cancel()
    _ = await task.result
    try result.get()
  }

  private func start(
    _ script: String,
    on client: DaemonClient
  ) async throws -> Session {
    try await client.createSession(
      SessionRequest(
        agent: .claude, workingDirectory: "/private/tmp", arguments: ["-c", script],
        executable: "/bin/sh", size: .standard))
  }

  private func show(
    _ session: Session,
    on client: DaemonClient,
    size: NSSize = NSSize(width: 700, height: 400)
  ) throws -> (SessionViewController, TerminalView) {
    let controller = SessionViewController(id: session.id, client: client)
    controller.view.frame = NSRect(origin: .zero, size: size)
    controller.view.layoutSubtreeIfNeeded()
    let terminal = try #require(controller.view.descendant(TerminalView.self))
    controller.connect()
    return (controller, terminal)
  }

  private func wait(
    _ comment: Comment,
    until condition: () -> Bool
  ) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition(), .now < deadline { try await Task.sleep(for: .milliseconds(1)) }
    #expect(condition(), comment)
  }

  private func text(_ terminal: TerminalView) -> String {
    String(decoding: terminal.getBufferAsData(), as: UTF8.self)
  }

  @Test func typesIntoASessionAndShowsHowItEnds() async throws {
    try await withDaemon { client in
      let session = try await start("stty size; read a; echo got-$a; read b; exit 3", on: client)
      let (controller, terminal) = try show(session, on: client)
      let dimensions = terminal.terminalDimensions
      #expect(dimensions.cols > 80)
      terminal.send(data: ArraySlice("one\r".utf8))
      try await wait("input") { text(terminal).contains("got-one") }

      // The session outlives the view, which starts over with the same contents.
      controller.connection.close()
      controller.connect()
      try await Task.sleep(for: .milliseconds(300))
      #expect(text(terminal).components(separatedBy: "got-one").count == 2)

      terminal.send(data: ArraySlice("two\r".utf8))
      let labels = { controller.view.visibleTexts }
      try await wait("exit") { labels().contains("The session exited (3).") }
    }
  }

  @Test func tellsTheSessionItsSize() async throws {
    try await withDaemon { client in
      let session = try await start("while read a; do stty size; done", on: client)
      let (controller, terminal) = try show(session, on: client)
      terminal.send(data: ArraySlice("\r".utf8))
      let first = terminal.terminalDimensions
      try await wait("size") { text(terminal).contains("\(first.rows) \(first.cols)") }
      controller.view.setFrameSize(NSSize(width: 500, height: 300))
      controller.view.layoutSubtreeIfNeeded()
      let second = terminal.terminalDimensions
      #expect(second != first)
      terminal.send(data: ArraySlice("\r".utf8))
      try await wait("new size") { text(terminal).contains("\(second.rows) \(second.cols)") }
      controller.connection.close()
    }
  }

  @Test func showsTheExitWhileInputIsStillBeingSent() async throws {
    try await withDaemon { client in
      for _ in 0..<5 {
        let session = try await start("head -c 3000000 /dev/zero | tr '\\0' x; exit 3", on: client)
        let (controller, _) = try show(session, on: client)
        try await wait("exit") {
          controller.connection.send(Data("a".utf8))
          return controller.view.descendant(NSButton.self)?.isHidden == false
            || controller.view.visibleTexts.contains("The session exited (3).")
        }
        #expect(controller.view.visibleTexts.contains("The session exited (3)."))
      }
    }
  }

  @Test func offersToReconnect() async throws {
    var kept: SessionViewController?
    try await withDaemon { client in
      let session = try await start("echo ready; read a", on: client)
      let (controller, terminal) = try show(session, on: client)
      try await wait("output") { text(terminal).contains("ready") }
      kept = controller
    }
    let controller = try #require(kept)
    try await wait("button") {
      controller.view.descendant(NSButton.self)?.isHiddenOrHasHiddenAncestor == false
    }
  }
}

extension NSView {
  func descendant<View: NSView>(_ type: View.Type) -> View? {
    self as? View ?? subviews.lazy.compactMap { $0.descendant(type) }.first
  }

  var visibleTexts: [String] {
    guard !isHidden else { return [] }
    return ((self as? NSTextField).map { [$0.stringValue] } ?? [])
      + subviews.flatMap(\.visibleTexts)
  }
}
