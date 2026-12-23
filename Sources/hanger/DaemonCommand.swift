import ArgumentParser
import Foundation
import HangerClient
import HangerCore

struct DaemonCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "daemon",
    abstract: "Manage hangerd on this Mac.",
    subcommands: [Status.self, Install.self, Uninstall.self]
  )

  struct Status: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show whether hangerd is running.")

    func run() async throws {
      let status = try await DaemonClient().status()
      print("hangerd \(status.version) is running (process \(status.processID)).")
    }
  }

  struct Install: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Start hangerd now and at every login.")

    @Flag(help: "Go ahead even if that ends running sessions.")
    var force = false

    func run() async throws {
      let client = DaemonClient()
      let agent = try LaunchAgent.current()
      try await requireNoSessions(for: agent, force: force)
      try await agent.install()
      for _ in 0..<50 {
        if let status = try? await client.status() {
          print("hangerd \(status.version) is running, and starts at login.")
          return
        }
        try await Task.sleep(for: .milliseconds(100))
      }
      let log = agent.paths.logs.path(percentEncoded: false)
      throw LaunchTimeout(description: "hangerd did not start. See the log in \(log)")
    }
  }

  struct Uninstall: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Stop hangerd and no longer start it at login.")

    @Flag(help: "Go ahead even if that ends running sessions.")
    var force = false

    func run() async throws {
      let agent = try LaunchAgent.current()
      try await requireNoSessions(for: agent, force: force)
      try await agent.uninstall()
      print("hangerd no longer starts at login.")
    }
  }
}

private struct LaunchTimeout: Error, CustomStringConvertible {
  let description: String
}

private func requireNoSessions(
  for agent: LaunchAgent,
  force: Bool
) async throws {
  guard !force, let paths = agent.installedPaths else { return }
  let sessions: [Session]
  do {
    sessions = try await DaemonClient(paths: paths).sessions()
  } catch DaemonClientError.notRunning {
    return
  }
  let count = sessions.count { $0.state.isAlive }
  guard count == 0 else {
    throw ValidationError("This would end \(count) running session(s). Use --force to go ahead.")
  }
}

extension LaunchAgent {
  fileprivate static func current() throws -> LaunchAgent {
    guard let executable = Bundle.main.executableURL else {
      throw ValidationError("Cannot tell where hanger is installed.")
    }
    return LaunchAgent(
      executable: executable.deletingLastPathComponent().appending(path: "hangerd"))
  }
}
