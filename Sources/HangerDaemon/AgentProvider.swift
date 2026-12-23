import Foundation
import HangerCore

struct HangerConnection: Equatable {
  var command: String
  var environment: [String: String]
}

struct AgentCommand: Equatable {
  var executable: String
  var arguments: [String]
}

protocol AgentProvider: Sendable {
  var executable: String { get }
  func resumeArguments(_ resume: Resume) -> [String]
  func connectionArguments(_ connection: HangerConnection) throws -> [String]
}

struct ClaudeProvider: AgentProvider {
  let executable = "claude"

  func resumeArguments(_ resume: Resume) -> [String] {
    switch resume {
    case .latest: ["--continue"]
    case .conversation(let id): ["--resume", id]
    }
  }

  func connectionArguments(_ connection: HangerConnection) throws -> [String] {
    struct Configuration: Encodable {
      struct Server: Encodable {
        var command: String
        var args: [String]
        var env: [String: String]
      }
      var mcpServers: [String: Server]
    }
    let server = Configuration.Server(
      command: connection.command, args: ["mcp"], env: connection.environment)
    let json = try JSONEncoder.plain.string(from: Configuration(mcpServers: ["hanger": server]))
    return ["--mcp-config=\(json)"]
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

  func connectionArguments(_ connection: HangerConnection) throws -> [String] {
    let environment = try connection.environment.sorted { $0.key < $1.key }
      .map { "\($0.key) = \(try Self.quoted($0.value))" }
    return [
      "command=\(try Self.quoted(connection.command))",
      #"args=["mcp"]"#,
      "env={ \(environment.joined(separator: ", ")) }",
      "tool_timeout_sec=86400",
    ].flatMap { ["-c", "mcp_servers.hanger.\($0)"] }
  }

  private static func quoted(_ text: String) throws -> String {
    try JSONEncoder.plain.string(from: text)
  }
}

extension JSONEncoder {
  fileprivate static var plain: JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return encoder
  }

  fileprivate func string(from value: some Encodable) throws -> String {
    String(decoding: try encode(value), as: UTF8.self)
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
  func agentCommand(connection: HangerConnection? = nil) throws -> AgentCommand {
    let provider = agent.provider
    let executable = executable ?? provider.executable
    let isAgent = executable.split(separator: "/").last.map(String.init) == provider.executable
    let connecting = try isAgent ? connection.map(provider.connectionArguments) ?? [] : []
    return AgentCommand(
      executable: executable,
      arguments: connecting + (resume.map(provider.resumeArguments) ?? []) + arguments)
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
