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

    @Option(
      help: """
        The Mac to run on: a paired one's name or ID, or auto for the one with the most room. The \
        session gets its own copy of the repository.
        """)
    var on: String?

    @Option(help: "The new branch for that copy.")
    var branch: String?

    @Flag(help: "Work in the directory with the same path on the other Mac, instead of a copy.")
    var noCopy = false

    @Option(help: "Work in a copy that already exists. See `hanger workspace list`.")
    var workspace: String?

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

    private var choosesHost: Bool { on == HostTable.automatic }

    private var sendsCopy: Bool { on != nil && !noCopy && workspace == nil }

    func validate() throws {
      if continueLatest && resume != nil {
        throw ValidationError("Use either --continue or --resume.")
      }
      if noCopy && on == nil { throw ValidationError("--no-copy needs --on.") }
      if noCopy && workspace != nil {
        throw ValidationError("Use either --no-copy or --workspace.")
      }
      if choosesHost && (workspace != nil || continueLatest || resume != nil) {
        throw ValidationError(
          """
          Copies and conversations stay on one Mac. Use --on with its name, or leave --on out if it \
          is this Mac.
          """)
      }
      if branch != nil && !sendsCopy { throw ValidationError("--branch needs a new copy.") }
      if sendsCopy && (continueLatest || resume != nil) {
        throw ValidationError(
          "A new copy has no conversations yet. Add --workspace or --no-copy.")
      }
      if !detach { try Terminal.requireInteractive() }
    }

    func run() async throws {
      let client =
        choosesHost ? try await HostTable.leastBusy() : try await HostTable.client(on: on)
      let directory = URL(filePath: repo, directoryHint: .isDirectory).standardizedFileURL
      var path = directory.path(percentEncoded: false)
      if path.count > 1, path.hasSuffix("/") { path.removeLast() }
      var copy: Workspace?
      if let workspace {
        path = try WorkspaceTable.find(workspace, in: try await client.workspaces()).directory
      } else if sendsCopy {
        let sent = try await WorkspaceTable.send(directory, branch: branch, to: client)
        copy = sent
        path = sent.directory
      }
      let session: Session
      do {
        session = try await client.createSession(
          SessionRequest(
            agent: agent,
            workingDirectory: path,
            resume: continueLatest ? .latest : resume.map(Resume.conversation),
            arguments: arguments,
            executable: executable,
            size: Terminal.size ?? .standard))
      } catch {
        if let copy { _ = try? await client.removeWorkspace(copy.id) }
        throw error
      }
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
      let hosts = try await DaemonClient().sessionsEverywhere()
      if hosts.allSatisfy({ $0.sessions?.isEmpty ?? true }) {
        print("No sessions.")
      } else {
        print(SessionTable.render(hosts))
      }
      SessionTable.warnAboutUnreachable(hosts)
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
      let (session, client) = try await SessionTable.locate(id)
      try await Terminal.attach(to: session.id, client: client)
    }
  }

  struct Stop: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Stop a session.")

    @Argument(help: "The session's ID, or the start of it.")
    var id: String

    func run() async throws {
      let (session, client) = try await SessionTable.locate(id)
      let stopped = try await client.stopSession(session.id)
      print("\(SessionTable.shortID(stopped)) \(SessionTable.describe(stopped.state))")
    }
  }
}

enum SessionTable {
  private static let shortIDLength = 8

  static func shortID(_ session: Session) -> String {
    String(session.id.uuidString.prefix(shortIDLength)).lowercased()
  }

  static func describe(_ state: SessionState) -> String {
    switch state {
    case .running: "running"
    case .waitingForInput: "waiting"
    case .exited(let code): "exited (\(code))"
    }
  }

  static func render(_ hosts: [HostSessions]) -> String {
    let showsHosts = hosts.count > 1
    let rows = hosts.flatMap { host in
      (host.sessions ?? []).map { session in
        [shortID(session), session.agent.rawValue, describe(session.state)]
          + (showsHosts ? [host.host?.name ?? "this Mac"] : [])
          + [
            session.createdAt.formatted(
              .iso8601.year().month().day().dateTimeSeparator(.space)
                .time(includingFractionalSeconds: false)),
            session.workingDirectory,
          ]
      }
    }
    let header =
      ["ID", "AGENT", "STATE"] + (showsHosts ? ["HOST"] : []) + ["STARTED", "DIRECTORY"]
    return Columns.align([header] + rows)
  }

  static func warnAboutUnreachable(_ hosts: [HostSessions]) {
    for case (let host?, nil) in hosts.map({ ($0.host, $0.sessions) }) {
      FileHandle.standardError.write(Data("\(host.name) could not be reached.\n".utf8))
    }
  }

  static func locate(_ prefix: String) async throws -> (Session, DaemonClient) {
    let client = DaemonClient()
    if prefix.count >= shortIDLength, let session = try? find(prefix, in: await client.sessions()) {
      return (session, client)
    }
    let hosts = try await client.sessionsEverywhere()
    do {
      let session = try find(prefix, in: hosts.flatMap { $0.sessions ?? [] })
      let owner = hosts.first { $0.sessions?.contains { $0.id == session.id } == true }
      return (session, client.on(owner?.host?.id))
    } catch {
      warnAboutUnreachable(hosts)
      throw error
    }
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
