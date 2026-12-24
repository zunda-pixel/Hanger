import Foundation
import HangerClient
import HangerCore

@testable import HangerDaemon

private struct NoSimulators: SimulatorControl {
  func devices() async throws -> [SimulatorDevice] { [] }
  func boot(_ id: String) async throws {}
  func shutDown(_ id: String) async throws {}
  func screenshot(
    _ request: ScreenshotRequest,
    to file: URL
  ) {}
  func log(
    _ request: LogRequest,
    onData: @escaping @Sendable (Data) async throws -> Void
  ) {}
}

struct TestDaemon {
  let root: URL
  var home: URL { root.appending(path: "home", directoryHint: .isDirectory) }
  var tools: URL { home.appending(path: "bin", directoryHint: .isDirectory) }

  /// Keeps the developer's shell and Git settings out of the tests.
  var environment: [String: String] {
    let home = home.path(percentEncoded: false)
    return [
      "SHELL": "/bin/zsh", "HOME": home, "ZDOTDIR": home,
      "PATH": "\(tools.path(percentEncoded: false)):/usr/bin:/bin",
    ]
  }
}

@MainActor
func withDaemon(_ body: (DaemonClient, TestDaemon) async throws -> Void) async throws {
  let test = TestDaemon(
    root: URL(filePath: "/private/tmp/hanger-ui-\(UUID().uuidString.prefix(8))"))
  defer { try? FileManager.default.removeItem(at: test.root) }
  try FileManager.default.createDirectory(
    at: test.tools, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
  let paths = HangerPaths(root: test.root)
  let server = DaemonServer(
    paths: paths,
    manager: SessionManager(environment: test.environment, stopGracePeriod: .seconds(1)),
    simulators: SimulatorPool(control: NoSimulators()),
    peers: PeerService(
      paths: paths, name: "test", port: 0, invitationLifetime: 60, usesBonjour: false),
    workspaces: WorkspaceManager(paths: paths, environment: test.environment))
  let (ready, continuation) = AsyncStream.makeStream(of: Void.self)
  let task = Task {
    defer { continuation.finish() }
    try await server.run { continuation.yield() }
  }
  for await _ in ready { break }
  let result: Result<Void, any Error>
  do {
    result = .success(try await body(DaemonClient(paths: paths), test))
  } catch {
    result = .failure(error)
  }
  task.cancel()
  _ = await task.result
  try result.get()
}
