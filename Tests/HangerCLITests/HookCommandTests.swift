import Foundation
import HangerCore
import Testing

@testable import hanger

@Suite struct HookCommandTests {
  @Test(arguments: [
    (#"{"hook_event_name":"PostToolUse","agent_id":"a1"}"#, "a1"),
    (#"{"hook_event_name":"PostToolUse"}"#, nil),
    ("", nil),
  ])
  func readsWhichAgentCalledTheHook(
    input: String,
    subagentID: String?
  ) {
    let report = HookCommand.report(.running, input: Data(input.utf8))
    #expect(report == ActivityReport(.running, subagentID: subagentID))
  }
}
