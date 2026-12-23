import Foundation
import HangerCore
import Testing

@testable import HangerDaemon

actor FakeSimulators: SimulatorControl {
  private(set) var booted: Set<String>
  private(set) var log: [String] = []
  private var failsToBoot = false
  private let names: [(id: String, type: String)]

  init(
    _ names: [(id: String, type: String)],
    booted: Set<String> = []
  ) {
    self.names = names
    self.booted = booted
  }

  func devices() -> [SimulatorDevice] {
    names.map {
      SimulatorDevice(
        id: $0.id, name: "\($0.type) \($0.id)", type: $0.type, runtime: "iOS 27.3",
        isBooted: booted.contains($0.id))
    }
  }

  func boot(_ id: String) async throws {
    if failsToBoot { throw SimctlError(description: "cannot boot") }
    try await Task.sleep(for: .milliseconds(5))
    booted.insert(id)
    log.append("boot \(id)")
  }

  func shutDown(_ id: String) {
    booted.remove(id)
    log.append("shutdown \(id)")
  }

  func setBooted(_ ids: Set<String>) { booted = ids }
  func setFailsToBoot(_ value: Bool) { failsToBoot = value }
}

@Suite(.timeLimit(.minutes(1))) struct SimulatorPoolTests {
  private let phones = [(id: "A", type: "Phone"), (id: "B", type: "Phone"), (id: "P", type: "Pad")]

  private func pool(
    _ control: FakeSimulators,
    idle: Duration = .seconds(60)
  ) -> SimulatorPool {
    SimulatorPool(control: control, idleTimeout: idle, pollInterval: .milliseconds(20))
  }

  private func request(
    _ device: String?,
    _ holder: SimulatorHolder = .session(UUID())
  ) -> SimulatorRequest {
    SimulatorRequest(device: device, holder: holder)
  }

  private func eventually(
    _ condition: () async throws -> Bool,
    sourceLocation: SourceLocation = #_sourceLocation
  ) async throws {
    for _ in 0..<400 {
      if try await condition() { return }
      try await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("The condition never became true.", sourceLocation: sourceLocation)
  }

  @Test func lendsEachSimulatorOnceAndQueuesTheRest() async throws {
    let control = FakeSimulators(phones)
    let pool = pool(control)
    let first = try await pool.take(request("Phone"))
    let second = try await pool.take(request("phone"))
    #expect(Set([first.id, second.id]) == ["A", "B"])
    #expect(first.isBooted && second.isBooted)

    let third = Task { try await pool.take(self.request("Phone")) }
    try await eventually { try await pool.overview().waiting.count == 1 }
    let fourth = Task { try await pool.take(self.request("Phone")) }
    try await eventually { try await pool.overview().waiting.count == 2 }
    #expect(try await pool.take(request("Pad")).id == "P")

    _ = await pool.release(.device(second.id))
    #expect(try await third.value.id == second.id)
    _ = await pool.release(.device(first.id))
    #expect(try await fourth.value.id == first.id)
    let log = await control.log
    #expect(log.sorted() == ["boot A", "boot B", "boot P"])
  }

  @Test func neverLendsOrStopsASimulatorSomeoneElseStarted() async throws {
    let control = FakeSimulators(phones, booted: ["A", "B"])
    let pool = pool(control, idle: .milliseconds(1))
    let overview = try await pool.overview()
    #expect(overview.simulators.map(\.availability) == [.usedOutsideHanger, .usedOutsideHanger, .free])

    let waiting = Task { try await pool.take(self.request("Phone")) }
    try await eventually { try await pool.overview().waiting.count == 1 }
    await control.setBooted(["A"])
    #expect(try await waiting.value.id == "B")
    await pool.shutDownAll()
    #expect(await control.booted == ["A"])
  }

  @Test func shutsDownAfterBeingIdleButNotWhileLent() async throws {
    let control = FakeSimulators(phones)
    let pool = pool(control, idle: .milliseconds(40))
    let holder = SimulatorHolder.session(UUID())
    let device = try await pool.take(request("Phone", holder))
    #expect(await pool.release(.heldBy(holder)) == [device.id])
    #expect(try await pool.take(request("Phone")).id == device.id)
    try await Task.sleep(for: .milliseconds(100))
    #expect(await control.booted == [device.id])
    _ = await pool.release(.device(device.id))
    try await eventually { await control.booted.isEmpty }
  }

  @Test func aHolderGetsOneSimulator() async throws {
    let pool = pool(FakeSimulators(phones))
    let holder = SimulatorHolder.session(UUID())
    let device = try await pool.take(request("Phone", holder))
    #expect(try await pool.take(request(nil, holder)).id == device.id)
    await #expect(throws: SimulatorPoolError.self) { try await pool.take(self.request("Pad", holder)) }
    #expect(try await pool.overview().simulators.count { $0.availability == .lent(to: holder) } == 1)
  }

  @Test func reportsAnUnknownDevice() async throws {
    let pool = pool(FakeSimulators(phones))
    await #expect(throws: SimulatorPoolError.noMatch("Watch", in: await FakeSimulators(phones).devices())) {
      try await pool.take(self.request("Watch"))
    }
  }

  @Test func givingUpLeavesTheQueue() async throws {
    let pool = pool(FakeSimulators([(id: "A", type: "Phone")]))
    _ = try await pool.take(request(nil))
    let waiting = Task { try await pool.take(self.request(nil)) }
    try await eventually { try await pool.overview().waiting.count == 1 }
    waiting.cancel()
    await #expect(throws: CancellationError.self) { try await waiting.value }
    #expect(try await pool.overview().waiting.isEmpty)
  }

  @Test func aFailedBootReturnsTheSimulator() async throws {
    let control = FakeSimulators([(id: "A", type: "Phone")])
    let pool = pool(control)
    await control.setFailsToBoot(true)
    await #expect(throws: SimctlError.self) { try await pool.take(self.request(nil)) }
    await control.setFailsToBoot(false)
    #expect(try await pool.take(request(nil)).id == "A")
  }

  @Test func theEndOfAHolderReturnsItsSimulatorAndItsPlaceInTheQueue() async throws {
    let pool = pool(FakeSimulators([(id: "A", type: "Phone")]))
    let process = Process()
    process.executableURL = URL(filePath: "/bin/sleep")
    process.arguments = ["60"]
    try process.run()
    defer { process.terminate() }
    _ = try await pool.take(request(nil, .process(process.processIdentifier)))

    let holder = SimulatorHolder.session(UUID())
    let abandoned = Task { try await pool.take(self.request(nil, holder)) }
    try await eventually { try await pool.overview().waiting.count == 1 }
    await pool.holderEnded(holder)
    await #expect(throws: SimulatorPoolError.holderEnded) { try await abandoned.value }

    let next = Task { try await pool.take(self.request(nil)) }
    try await eventually { try await pool.overview().waiting.count == 1 }
    process.terminate()
    #expect(try await next.value.id == "A")
  }

  @Test func refusesAProcessThatDoesNotExist() async throws {
    let pool = pool(FakeSimulators(phones))
    await #expect(throws: SimulatorPoolError.unknownProcess(-1)) {
      try await pool.take(self.request(nil, .process(-1)))
    }
  }

  @Test func readsTheListFromSimctl() throws {
    let json = """
      {"devicetypes": [{"identifier": "T.18", "name": "iPhone 18 Pro"}],
       "runtimes": [{"identifier": "R.27", "name": "iOS 27.3"}, {"identifier": "R.26", "name": "iOS 26.4"}],
       "devices": {
         "R.26": [{"udid": "3", "name": "Old", "state": "Shutdown", "isAvailable": true, "deviceTypeIdentifier": "T.18"}],
         "R.27": [
           {"udid": "2", "name": "Mine 10", "state": "Booted", "isAvailable": true, "deviceTypeIdentifier": "T.18"},
           {"udid": "1", "name": "Mine 2", "state": "Shutdown", "isAvailable": true, "deviceTypeIdentifier": "T.18"},
           {"udid": "0", "name": "Gone", "state": "Shutdown", "isAvailable": false}]}}
      """
    let devices = try SimctlList.devices(from: Data(json.utf8))
    #expect(devices.map(\.id) == ["1", "2", "3"])
    #expect(devices.map(\.isBooted) == [false, true, false])
    #expect(devices[1].runtime == "iOS 27.3")
    #expect(devices[1].matches("iphone 18 pro") && devices[1].matches("Mine 10"))
  }
}
