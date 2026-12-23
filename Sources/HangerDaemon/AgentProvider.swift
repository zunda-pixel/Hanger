import HangerCore

struct AgentCommand: Equatable {
  var executable: String
  var arguments: [String]
}

/// What Hanger needs to know to start one kind of agent.
protocol AgentProvider: Sendable {
  var executable: String { get }
  func resumeArguments(_ resume: Resume) -> [String]
}

struct ClaudeProvider: AgentProvider {
  let executable = "claude"

  func resumeArguments(_ resume: Resume) -> [String] {
    switch resume {
    case .latest: ["--continue"]
    case .conversation(let id): ["--resume", id]
    }
  }
}

struct CodexProvider: AgentProvider {
  let executable = "codex"

  func resumeArguments(_ resume: Resume) -> [String] {
    switch resume {
    case .latest: ["resume", "--last"]
    case .conversation(let id): ["resume", id]
    }
  }
}

extension AgentKind {
  var provider: any AgentProvider {
    switch self {
    case .claude: ClaudeProvider()
    case .codex: CodexProvider()
    }
  }
}

extension SessionRequest {
  var agentCommand: AgentCommand {
    let provider = agent.provider
    return AgentCommand(
      executable: executable ?? provider.executable,
      arguments: (resume.map(provider.resumeArguments) ?? []) + arguments)
  }
}

/// Starts commands through the user's login shell.
///
/// launchd gives the daemon a bare `PATH`. The shell's startup files supply the one agents are on.
struct LoginShell {
  let path: String

  init(environment: [String: String]) {
    let shell = environment["SHELL"] ?? ""
    let name = shell.split(separator: "/").last
    path = name == "zsh" || name == "bash" ? shell : "/bin/zsh"
  }

  func arguments(for command: AgentCommand) -> [String] {
    ["-l", "-i", "-c", #"exec "$0" "$@""#, command.executable] + command.arguments
  }

  static func environment(
    from base: [String: String], sessionID: String
  ) -> [String: String] {
    var environment = base
    // Set when the daemon itself was started by Claude Code. Sessions are not nested in that one.
    environment["CLAUDECODE"] = nil
    environment["TERM"] = "xterm-256color"
    environment["COLORTERM"] = "truecolor"
    environment["HANGER_SESSION_ID"] = sessionID
    return environment
  }
}
