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
      SessionShims(paths: paths, toolDirectory: $0.deletingLastPathComponent())
    }
    var port = HostAddress.defaultPort
    if let text = ProcessInfo.processInfo.environment[HostAddress.portVariable] {
      guard let number = UInt16(text), number > 0 else {
        throw ValidationError("\(HostAddress.portVariable) must be a port number.")
      }
      port = number
    }
    let server = DaemonServer(
      paths: paths, manager: SessionManager(shims: shims),
      peers: PeerService(paths: paths, port: port))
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
