import HangerCore
import Network
import Testing

@Suite(.timeLimit(.minutes(1))) struct FrameConnectionTests {
  @Test func startingInACancelledTaskFails() async {
    let task = Task {
      unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
      let connection = FrameConnection(
        NWConnection(to: .unix(path: "/tmp/hanger-nowhere.sock"), using: .tcp))
      try await connection.start()
    }
    await #expect(throws: (any Error).self) { try await task.value }
  }
}
