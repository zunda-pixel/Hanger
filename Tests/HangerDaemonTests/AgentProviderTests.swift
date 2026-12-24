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
  ) {
    let request = SessionRequest(
      agent: agent, workingDirectory: "/", resume: resume, arguments: ["--model", "x y"])
    let command = request.agentCommand
    #expect([command.executable] + command.arguments == expected + ["--model", "x y"])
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
