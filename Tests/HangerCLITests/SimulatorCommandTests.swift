import ArgumentParser
import Foundation
import HangerCore
import Testing

@testable import hanger

@Suite struct SimulatorCommandTests {
  @Test func choosesWhoHoldsTheSimulator() throws {
    let id = UUID()
    let session = ["HANGER_SESSION_ID": id.uuidString]
    #expect(try OwnerOptions.holder(ownerPID: 7, environment: session) == .process(7))
    #expect(try OwnerOptions.holder(ownerPID: nil, environment: session) == .session(id))
    #expect(throws: (any Error).self) { try OwnerOptions.holder(ownerPID: nil, environment: [:]) }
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

  @Test func choosesARunningSimulator() throws {
    let session = SimulatorHolder.session(UUID())
    func status(
      _ id: String,
      isBooted: Bool = true,
      _ availability: SimulatorAvailability = .usedOutsideHanger
    ) -> SimulatorStatus {
      SimulatorStatus(
        device: SimulatorDevice(
          id: id, name: "Phone \(id)", type: "Phone", runtime: "iOS 27.3", isBooted: isBooted),
        availability: availability)
    }
    func find(
      _ query: String?,
      _ simulators: SimulatorStatus...
    ) throws -> String {
      try RunningSimulatorOptions.find(
        query, heldBy: session, in: SimulatorOverview(simulators: simulators, waiting: []))
    }
    let off = status("0", isBooted: false, .free)
    #expect(try find(nil, off, status("1")) == "1")
    #expect(try find("phone 2", off, status("1"), status("2")) == "2")
    // The one that the session holds comes first, but only if it is the one asked for.
    #expect(try find(nil, status("1"), status("2", .lent(to: session))) == "2")
    #expect(try find("phone 1", status("1"), status("2", .lent(to: session))) == "1")
    #expect(throws: ValidationError.self) { try find(nil, status("1"), status("2")) }
    #expect(throws: ValidationError.self) { try find("Phone 0", off, status("1")) }
    #expect(throws: ValidationError.self) { try find(nil, off) }
  }
}
