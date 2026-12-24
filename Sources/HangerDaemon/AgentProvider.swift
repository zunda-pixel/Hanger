import HangerCore

struct AgentCommand: Equatable {
  var executable: String
  var arguments: [String]
}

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

struct LoginShell {
  let path: String

  init(environment: [String: String]) {
    let shell = environment["SHELL"] ?? ""
    let name = shell.split(separator: "/").last
    path = name == "zsh" || name == "bash" ? shell : "/bin/zsh"
  }

  func arguments(for command: AgentCommand) -> [String] {
    ["-l", "-i", "-c", #"PATH="${HANGER_SHIMS:+$HANGER_SHIMS:}$PATH"; exec "$0" "$@""#, command.executable] + command.arguments
  }

  static func environment(
    from base: [String: String],
    sessionID: String
  ) -> [String: String] {
    var environment = base
    environment["CLAUDECODE"] = nil
    environment["TERM"] = "xterm-256color"
    environment["COLORTERM"] = "truecolor"
    environment["HANGER_SESSION_ID"] = sessionID
    return environment
  }
}
