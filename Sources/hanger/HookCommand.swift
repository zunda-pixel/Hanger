import ArgumentParser
import Darwin
import Foundation
import HangerClient
import HangerCore

struct HookCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "hook",
    abstract: "Tell hangerd what this session's agent is doing.",
    discussion: "Agents that Hanger starts call this themselves. It never fails, so it cannot stop them.",
    shouldDisplay: false)

  @Argument(help: "What the agent is doing now.")
  var activity: AgentActivity

  struct Input: Decodable {
    var agent_id: String?
  }

  static func report(
    _ activity: AgentActivity,
    input: Data
  ) -> ActivityReport {
    let input = try? JSONDecoder().decode(Input.self, from: input)
    return ActivityReport(activity, subagentID: input?.agent_id)
  }

  func run() async {
    let variable = ProcessInfo.processInfo.environment["HANGER_SESSION_ID"]
    guard let id = variable.flatMap(UUID.init) else { return }
    let input = isatty(STDIN_FILENO) == 0 ? try? FileHandle.standardInput.readToEnd() : nil
    _ = try? await DaemonClient().report(Self.report(activity, input: input ?? Data()), for: id)
  }
}
