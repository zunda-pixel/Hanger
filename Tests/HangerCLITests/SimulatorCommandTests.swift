import Foundation
import HangerCore
import Testing

@testable import hanger

@Suite struct SimulatorCommandTests {
  @Test func choosesWhoHoldsTheSimulator() {
    let id = UUID()
    let session = ["HANGER_SESSION_ID": id.uuidString]
    #expect(OwnerOptions.holder(ownerPID: 7, environment: session, parent: 9) == .process(7))
    #expect(OwnerOptions.holder(ownerPID: nil, environment: session, parent: 9) == .session(id))
    #expect(OwnerOptions.holder(ownerPID: nil, environment: [:], parent: 9) == .process(9))
  }

  @Test func showsWhoUsesEachSimulator() {
    let device = SimulatorDevice(
      id: "U1", name: "iPhone 18 Pro 1", type: "iPhone 18 Pro", runtime: "iOS 27.3", isBooted: true)
    let overview = SimulatorOverview(
      simulators: [SimulatorStatus(device: device, availability: .lent(to: .process(42)))],
      waiting: [SimulatorRequest(device: "iPhone 18 Pro", holder: .process(43))])
    #expect(
      SimulatorTable.render(overview) == """
        NAME             RUNTIME   USE         STATE   UDID
        iPhone 18 Pro 1  iOS 27.3  process 42  booted  U1
        Waiting: process 43 for iPhone 18 Pro
        """)
  }
}
