import Foundation
import Testing

@testable import HangerCore

@Suite struct PlacementTests {
  private func host(
    _ name: String?,
    cores: Int = 10,
    usage: Double = 0,
    memory: Int64 = 16,
    pressure: MemoryPressure = .normal,
    heat: ThermalPressure = .nominal,
    disk: Int64? = 100,
    sessions: Int = 0
  ) -> HostResources {
    HostResources(
      host: name.map {
        PairedHost(id: $0, name: $0, address: HostAddress(name: "127.0.0.1"))
      },
      resources: ResourceSnapshot(
        coreCount: cores, processorUsage: usage, memoryByteCount: 64 << 30,
        availableMemoryByteCount: memory << 30, memoryPressure: pressure, thermalPressure: heat,
        availableDiskByteCount: disk.map { $0 * 1_000_000_000 },
        sessions: (0..<sessions).map { _ in
          SessionUsage(sessionID: UUID(), coreUsage: 0, memoryByteCount: 0)
        }))
  }

  private func best(_ hosts: HostResources...) -> String? {
    let first = Placement.best(among: hosts)
    #expect(Placement.best(among: hosts.reversed()) == first)
    return first.map { $0.host?.name ?? "this Mac" }
  }

  @Test func prefersTheMacWithMoreRoom() {
    #expect(best(host(nil, usage: 0.9), host("other", usage: 0.1)) == "other")
    #expect(best(host(nil, memory: 2), host("other", memory: 16)) == "other")
    // Many idle cores do not help when memory is short.
    #expect(best(host("a", cores: 24, memory: 3), host("b", cores: 8, memory: 12)) == "b")
  }

  @Test func countsSessionsThatAreQuietRightNow() {
    #expect(best(host("a", sessions: 3), host("b")) == "b")
  }

  @Test func staysOnThisMacWhenOthersAreHardlyBetter() {
    #expect(best(host("other"), host(nil)) == "this Mac")
    #expect(best(host("other", memory: 17), host(nil, memory: 16)) == "this Mac")
  }

  @Test func avoidsMacsUnderStrain() {
    let small = host("small", cores: 4, usage: 0.7, memory: 3)
    #expect(best(host(nil, pressure: .warning), small) == "small")
    #expect(best(host(nil, heat: .serious), small) == "small")
    #expect(best(host(nil, disk: 10), small) == "small")
    #expect(best(host(nil, heat: .fair, disk: nil), small) == "this Mac")
    #expect(best(host("a", pressure: .critical), host("b", pressure: .warning)) == "b")
  }

  @Test func ignoresMacsThatDidNotAnswer() {
    let silent = HostResources(host: nil, resources: nil)
    #expect(best(silent, host("other", pressure: .critical)) == "other")
    #expect(best(silent) == nil)
  }
}
