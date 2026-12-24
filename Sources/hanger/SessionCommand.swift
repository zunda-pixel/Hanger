import ArgumentParser
import Foundation
import HangerClient
import HangerCore

struct SessionCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "session",
    abstract: "Start, list, attach to and stop agent sessions.",
    subcommands: [New.self, List.self, Attach.self, Stop.self]
  )

  struct New: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Start an agent and attach to it.",
      discussion: "The agent keeps running after you detach with \(DetachKey.name).")

    @Option(help: "The agent to run.")
    var agent: AgentKind

    @Option(help: "The directory to work in.", completion: .directory)
    var repo = "."

    @Flag(name: .customLong("continue"), help: "Pick up the latest conversation.")
    var continueLatest = false

    @Option(help: "Pick up the conversation with this agent-specific ID.")
    var resume: String?

    @Option(help: "The agent's command or path, if it is not the usual one.")
    var executable: String?

    @Flag(name: .shortAndLong, help: "Print the session's ID instead of attaching.")
    var detach = false

    @Argument(parsing: .postTerminator, help: "Arguments for the agent, after --.")
    var arguments: [String] = []

    func validate() throws {
      if continueLatest && resume != nil {
        throw ValidationError("Use either --continue or --resume.")
      }
      if !detach { try Terminal.requireInteractive() }
    }

    func run() async throws {
      let client = DaemonClient()
      let directory = URL(filePath: repo, directoryHint: .isDirectory).standardizedFileURL
      var path = directory.path(percentEncoded: false)
      if path.count > 1, path.hasSuffix("/") { path.removeLast() }
      let session = try await client.createSession(
        SessionRequest(
          agent: agent,
          workingDirectory: path,
          resume: continueLatest ? .latest : resume.map(Resume.conversation),
          arguments: arguments,
          executable: executable,
          size: Terminal.size ?? .standard))
      if detach {
        print(session.id.uuidString)
      } else {
        try await Terminal.attach(to: session.id, client: client)
      }
    }
  }

  struct List: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List sessions.")

    func run() async throws {
      let sessions = try await DaemonClient().sessions()
      if sessions.isEmpty {
        print("No sessions.")
      } else {
        print(SessionTable.render(sessions))
      }
    }
  }

  struct Attach: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Attach to a session.",
      discussion: "Detach with \(DetachKey.name). The session keeps running.")

    @Argument(help: "The session's ID, or the start of it.")
    var id: String

    func validate() throws { try Terminal.requireInteractive() }

    func run() async throws {
      let client = DaemonClient()
      let session = try SessionTable.find(id, in: try await client.sessions())
      try await Terminal.attach(to: session.id, client: client)
    }
  }

  struct Stop: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Stop a session.")

    @Argument(help: "The session's ID, or the start of it.")
    var id: String

    func run() async throws {
      let client = DaemonClient()
      let session = try SessionTable.find(id, in: try await client.sessions())
      let stopped = try await client.stopSession(session.id)
      print("\(SessionTable.shortID(stopped)) \(SessionTable.describe(stopped.state))")
    }
  }
}

enum SessionTable {
  static func shortID(_ session: Session) -> String {
    String(session.id.uuidString.prefix(8)).lowercased()
  }

  static func describe(_ state: SessionState) -> String {
    switch state {
    case .running: "running"
    case .waitingForInput: "waiting"
    case .exited(let code): "exited (\(code))"
    }
  }

  static func render(_ sessions: [Session]) -> String {
    let rows =
      [["ID", "AGENT", "STATE", "STARTED", "DIRECTORY"]]
      + sessions.map {
        [
          shortID($0), $0.agent.rawValue, describe($0.state),
          $0.createdAt.formatted(.iso8601.year().month().day().dateTimeSeparator(.space)
            .time(includingFractionalSeconds: false)),
          $0.workingDirectory,
        ]
      }
    let widths = rows[0].indices.map { column in rows.map { $0[column].count }.max() ?? 0 }
    return rows.map { row in
      zip(row, widths).map { $0.padding(toLength: max($1, $0.count), withPad: " ", startingAt: 0) }
        .joined(separator: "  ").trimmingCharacters(in: .whitespaces)
    }.joined(separator: "\n")
  }

  static func find(
    _ prefix: String,
    in sessions: [Session]
  ) throws -> Session {
    let matches = sessions.filter {
      !prefix.isEmpty && $0.id.uuidString.lowercased().hasPrefix(prefix.lowercased())
    }
    guard let match = matches.first else {
      throw ValidationError("No session's ID starts with “\(prefix)”.")
    }
    guard matches.count == 1 else {
      throw ValidationError("Several sessions' IDs start with “\(prefix)”. Give more of it.")
    }
    return match
  }
}
