import ArgumentParser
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

  func run() async {
    let variable = ProcessInfo.processInfo.environment["HANGER_SESSION_ID"]
    guard let id = variable.flatMap(UUID.init) else { return }
    _ = try? await DaemonClient().report(activity, for: id)
  }
}
