import Foundation
import HangerCore

struct HangerConnection: Equatable {
  var command: String
  var environment: [String: String]
}

struct ActivityHook {
  var event: String
  var matcher: String?
  var activity: AgentActivity

  init(
    _ event: String,
    matcher: String? = nil,
    _ activity: AgentActivity
  ) {
    self.event = event
    self.matcher = matcher
    self.activity = activity
  }

  static let common = [
    ActivityHook("SessionStart", matcher: "startup|resume|clear", .waiting),
    ActivityHook("UserPromptSubmit", .prompted),
    ActivityHook("PermissionRequest", .waiting),
    ActivityHook("PostToolUse", .running),
    ActivityHook("SubagentStop", .running),
    ActivityHook("Stop", .waiting),
    ActivityHook("Interrupt", .waiting),
  ]

  static let timeout = 3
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

  private static let hooks =
    ActivityHook.common + [
      ActivityHook("PostToolUseFailure", .running),
      ActivityHook("PreToolUse", matcher: "AskUserQuestion|ExitPlanMode", .waiting),
      ActivityHook(
        "Notification", matcher: "idle_prompt|elicitation_dialog|elicitation_url_dialog", .waiting),
      ActivityHook("StopFailure", .waiting),
    ]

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
    return ["--mcp-config=\(json)", "--settings=\(try settings(connection))"]
  }

  private func settings(_ connection: HangerConnection) throws -> String {
    struct Settings: Encodable {
      struct Group: Encodable {
        var matcher: String?
        var hooks: [Handler]
      }
      struct Handler: Encodable {
        var type = "command"
        var command: String
        var args: [String]
        var timeout = ActivityHook.timeout
      }
      var hooks: [String: [Group]]
    }
    let groups = Self.hooks.map { hook in
      let handler = Settings.Handler(
        command: connection.command, args: ["hook", hook.activity.rawValue])
      return (hook.event, [Settings.Group(matcher: hook.matcher, hooks: [handler])])
    }
    return try JSONEncoder.plain.string(
      from: Settings(hooks: Dictionary(uniqueKeysWithValues: groups)))
  }
}

struct CodexProvider: AgentProvider {
  let executable = "codex"

  private static let hooks =
    ActivityHook.common + [ActivityHook("PreToolUse", matcher: "^request_user_input$", .waiting)]

  func resumeArguments(_ resume: Resume) -> [String] {
    switch resume {
    case .latest: ["resume", "--last"]
    case .conversation(let id): ["resume", id]
    }
  }

  func connectionArguments(_ connection: HangerConnection) throws -> [String] {
    let environment = try connection.environment.sorted { $0.key < $1.key }
      .map { "\($0.key) = \(try Self.quoted($0.value))" }
    let server = [
      "command=\(try Self.quoted(connection.command))",
      #"args=["mcp"]"#,
      "env={ \(environment.joined(separator: ", ")) }",
      "tool_timeout_sec=86400",
    ].map { "mcp_servers.hanger.\($0)" }
    return try (server + hooks(connection)).flatMap { ["-c", $0] }
  }

  private func hooks(_ connection: HangerConnection) throws -> [String] {
    let executable = "'\(connection.command.replacing("'", with: #"'\''"#))'"
    return try Self.hooks.map { hook in
      let command = try Self.quoted("\(executable) hook \(hook.activity.rawValue)")
      let matcher = try hook.matcher.map { "matcher=\(try Self.quoted($0)), " } ?? ""
      let handler = #"{ type="command", command=\#(command), timeout=\#(ActivityHook.timeout) }"#
      return "hooks.\(hook.event)=[{ \(matcher)hooks=[\(handler)] }]"
    }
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
    environment[Job.environmentVariable] = nil
    environment["TERM"] = "xterm-256color"
    environment["COLORTERM"] = "truecolor"
    environment["HANGER_SESSION_ID"] = sessionID
    return environment
  }
}
