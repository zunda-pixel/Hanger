import Foundation
import Testing

@testable import HangerCore

@Suite struct SessionTests {
  @Test(arguments: [SessionState.running, .waitingForInput, .exited(code: 137)])
  func survivesCoding(state: SessionState) throws {
    let session = Session(agent: .codex, workingDirectory: "/tmp/repo", state: state)
    let decoded = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
    #expect(decoded == session)
  }

  @Test func onlyExitedSessionsAreDead() {
    #expect(SessionState.running.isAlive)
    #expect(SessionState.waitingForInput.isAlive)
    #expect(!SessionState.exited(code: 0).isAlive)
  }
}
