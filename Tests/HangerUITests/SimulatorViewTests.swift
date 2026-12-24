import AppKit
import HangerClient
import HangerCore
import Synchronization
import Testing

@testable import HangerUI

@MainActor
@Suite(.timeLimit(.minutes(1))) struct SimulatorViewTests {
  private let session = Session(agent: .codex, workingDirectory: "/src/app")

  private func status(
    _ id: String,
    _ availability: SimulatorAvailability,
    isBooted: Bool = false
  ) -> SimulatorStatus {
    SimulatorStatus(
      device: SimulatorDevice(
        id: id, name: "Phone \(id)", type: "iPhone", runtime: "iOS 27", isBooted: isBooted),
      availability: availability)
  }

  @Test func listsWaitingAndUsedSimulatorsFirst() {
    let stranger = UUID()
    let rows = SimulatorRow.rows(
      for: SimulatorOverview(
        simulators: [
          status("A", .free), status("B", .lent(to: .session(session.id))),
          status("C", .free, isBooted: true), status("D", .usedOutsideHanger),
          status("E", .lent(to: .process(42))),
        ],
        waiting: [
          SimulatorRequest(device: nil, holder: .session(stranger)),
          SimulatorRequest(device: "B", holder: .process(7)),
        ]), sessions: [SessionSummary(session, on: nil)])
    #expect(
      rows.map(\.name) == [
        "Any simulator", "Phone B", "Phone B", "Phone D", "Phone E", "Phone A", "Phone C",
      ])
    #expect(
      rows.map(\.use) == [
        "Session \(stranger.uuidString.prefix(8).lowercased()) is waiting",
        "Process 7 is waiting", "app (Codex)", "In use outside Hanger", "Process 42", "Free",
        "Free, still running",
      ])
  }

  @Test func ignoresTheAnswerOfAMacThatIsNoLongerShown() async throws {
    let (gate, opener) = AsyncStream.makeStream(of: Void.self)
    let asked = Mutex(false)
    let (slow, fast) = (status("slow", .free), status("fast", .free))
    let controller = SimulatorsViewController { host in
      guard host == "slow" else { return SimulatorOverview(simulators: [fast], waiting: []) }
      asked.withLock { $0 = true }
      for await _ in gate { break }
      return SimulatorOverview(simulators: [slow], waiting: [])
    }
    controller.loadViewIfNeeded()
    controller.show(hostID: "slow", sessions: [])
    let first = Task { await controller.refresh() }
    while !asked.withLock({ $0 }) { await Task.yield() }
    controller.show(hostID: "fast", sessions: [])
    await controller.refresh()
    opener.yield()
    await first.value
    #expect(controller.rows.map(\.name) == ["Phone fast"])
  }

  @Test func keepsTheListWhileAMacDoesNotAnswer() async {
    struct Failure: Error, CustomStringConvertible { let description = "No answer." }
    let fails = Mutex(false)
    let phone = status("A", .lent(to: .session(session.id)))
    let controller = SimulatorsViewController { _ in
      if fails.withLock({ $0 }) { throw Failure() }
      return SimulatorOverview(simulators: [phone], waiting: [])
    }
    controller.loadViewIfNeeded()
    controller.show(hostID: "local", sessions: [])
    #expect(controller.view.visibleTexts.contains("Looking for simulators…"))
    await controller.refresh()
    #expect(!controller.view.visibleTexts.contains("Looking for simulators…"))

    fails.withLock { $0 = true }
    await controller.refresh()
    #expect(controller.view.visibleTexts.contains("No answer."))
    // The session's name arrives with the list of sessions, not with the simulators.
    controller.show(hostID: "local", sessions: [SessionSummary(session, on: nil)])
    #expect(controller.rows.map(\.use) == ["app (Codex)"])
    #expect(controller.view.visibleTexts.contains("No answer."))

    controller.show(hostID: "studio", sessions: [])
    #expect(controller.rows.isEmpty)
  }

  @Test func looksAgainOnlyWhileVisible() async throws {
    let count = Mutex(0)
    func read() -> Int { count.withLock { $0 } }
    let controller = SimulatorsViewController(interval: .milliseconds(10)) { _ in
      count.withLock { $0 += 1 }
      return SimulatorOverview(simulators: [], waiting: [])
    }
    // Nobody can see it yet, so it must not start `simctl` over and over.
    controller.show(hostID: "local", sessions: [])
    controller.viewWillAppear()
    try await Task.sleep(for: .milliseconds(100))
    #expect(read() == 0)

    controller.isWindowVisible = true
    let deadline = ContinuousClock.now + .seconds(5)
    while read() < 3, .now < deadline { try await Task.sleep(for: .milliseconds(1)) }
    #expect(read() >= 3)

    controller.isWindowVisible = false
    try await Task.sleep(for: .milliseconds(50))
    let last = read()
    try await Task.sleep(for: .milliseconds(100))
    #expect(read() == last)
  }

  @Test func looksAtOnceWhenItBecomesVisible() async throws {
    let count = Mutex(0)
    let controller = SimulatorsViewController(interval: .seconds(3600)) { _ in
      count.withLock { $0 += 1 }
      return SimulatorOverview(simulators: [], waiting: [])
    }
    controller.show(hostID: "local", sessions: [])
    controller.viewWillAppear()
    for number in 1...2 {
      controller.isWindowVisible = true
      let deadline = ContinuousClock.now + .seconds(5)
      while count.withLock({ $0 }) < number, .now < deadline {
        try await Task.sleep(for: .milliseconds(1))
      }
      #expect(count.withLock { $0 } == number)
      controller.isWindowVisible = false
    }
  }

  @Test func saysWhenTheOtherMacIsTooOld() async {
    let controller = SimulatorsViewController { _ in
      // What versions without this list answer.
      throw DaemonClientError.rejected("This request is not available from another Mac.")
    }
    controller.loadViewIfNeeded()
    controller.show(hostID: "studio", sessions: [])
    await controller.refresh()
    #expect(
      controller.view.visibleTexts.contains("Update Hanger on that Mac to see its simulators."))
  }
}
