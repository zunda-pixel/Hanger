import ArgumentParser
import Dispatch
import Foundation
import HangerCore
import HangerDaemon

@main
struct HangerdCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "hangerd",
    abstract: "The Hanger daemon. Owns this Mac's sessions, simulators and builds.",
    version: HangerVersion.current
  )

  func run() async throws {
    let paths = HangerPaths()
    let shims = Bundle.main.executableURL.map {
      SessionShims(
        paths: paths,
        executable: $0.deletingLastPathComponent().appending(path: "hanger-shim"))
    }
    let server = DaemonServer(paths: paths, manager: SessionManager(shims: shims))
    let task = Task {
      try await server.run {
        let line = "hangerd is listening on \(paths.socket.path(percentEncoded: false))\n"
        FileHandle.standardError.write(Data(line.utf8))
      }
    }
    let sources = [SIGTERM, SIGINT].map { number in
      signal(number, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
      source.setEventHandler { task.cancel() }
      source.activate()
      return source
    }
    defer { sources.forEach { $0.cancel() } }
    do {
      try await task.value
    } catch is CancellationError {
    }
  }
}
