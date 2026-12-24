import HangerCore
import Testing

@testable import HangerDaemon

@Suite struct AgentProviderTests {
  @Test(arguments: [
    (AgentKind.claude, nil, ["claude"]),
    (.claude, Resume.latest, ["claude", "--continue"]),
    (.claude, .conversation("abc"), ["claude", "--resume", "abc"]),
    (.codex, nil, ["codex"]),
    (.codex, .latest, ["codex", "resume", "--last"]),
    (.codex, .conversation("abc"), ["codex", "resume", "abc"]),
  ])
  func buildsCommands(
    agent: AgentKind,
    resume: Resume?,
    expected: [String]
  ) throws {
    let request = SessionRequest(
      agent: agent, workingDirectory: "/", resume: resume, arguments: ["--model", "x y"])
    let command = try request.agentCommand()
    #expect([command.executable] + command.arguments == expected + ["--model", "x y"])
  }

  @Test func connectsAgentsToHanger() throws {
    let connection = HangerConnection(
      command: "/a b/\"hanger", environment: ["HANGER_SESSION_ID": "ID", "HANGER_HOME": "/日本"])
    var request = SessionRequest(agent: .claude, workingDirectory: "/", resume: .latest)
    let claude = try request.agentCommand(connection: connection).arguments
    #expect(
      claude.first
        == #"--mcp-config={"mcpServers":{"hanger":{"args":["mcp"],"command":"/a b/\"hanger","env":{"HANGER_HOME":"/日本","HANGER_SESSION_ID":"ID"}}}}"#
    )
    #expect(claude.last == "--continue")
    #expect(claude.count == 3)
    #expect(claude[1].hasPrefix(#"--settings={"hooks":{"#))
    #expect(
      claude[1].contains(
        #""Stop":[{"hooks":[{"args":["hook","waiting"],"command":"/a b/\"hanger","timeout":3,"type":"command"}]}]"#
      ))

    request.agent = .codex
    let codex = try request.agentCommand(connection: connection).arguments
    #expect(
      codex.prefix(8) == [
        "-c", #"mcp_servers.hanger.command="/a b/\"hanger""#,
        "-c", #"mcp_servers.hanger.args=["mcp"]"#,
        "-c", #"mcp_servers.hanger.env={ HANGER_HOME = "/日本", HANGER_SESSION_ID = "ID" }"#,
        "-c", "mcp_servers.hanger.tool_timeout_sec=86400",
      ])
    #expect(
      codex.contains(
        #"hooks.SessionStart=[{ matcher="startup|resume|clear", hooks=[{ type="command", command="'/a b/\"hanger' hook waiting", timeout=3 }] }]"#
      ))
    #expect(codex.contains { $0.hasPrefix(#"hooks.PreToolUse=[{ matcher="^request_user_input$""#) })
    #expect(codex.suffix(2) == ["resume", "--last"])
    #expect(!codex.contains { $0.hasPrefix("hooks.") && $0.contains("ID") })

    request.executable = "/bin/sh"
    #expect(try request.agentCommand(connection: connection).arguments == ["resume", "--last"])
  }

  @Test(arguments: [
    (["SHELL": "/bin/bash"], "/bin/bash"),
    (["SHELL": "/opt/homebrew/bin/zsh"], "/opt/homebrew/bin/zsh"),
    (["SHELL": "/opt/homebrew/bin/fish"], "/bin/zsh"),
    ([:], "/bin/zsh"),
  ])
  func usesAShellThatUnderstandsTheCommand(
    environment: [String: String],
    expected: String
  ) {
    #expect(LoginShell(environment: environment).path == expected)
  }
}
