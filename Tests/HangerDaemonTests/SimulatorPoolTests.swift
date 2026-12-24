import Foundation
import HangerCore
import Testing

@testable import HangerDaemon

actor FakeSimulators: SimulatorControl {
  private(set) var booted: Set<String>
  private(set) var booting: Set<String> = []
  private(set) var log: [String] = []
  private(set) var openRequests = 0
  private var failsToBoot = false
  private var failsToShutDown = false
  private var listFailures = 0
  private var bootTime = Duration.milliseconds(5)
  private var shutdownTime = Duration.zero
  private let others: [SimulatorDevice]
  private let names: [(id: String, type: String)]

  init(
    _ names: [(id: String, type: String)],
    booted: Set<String> = [],
    others: [SimulatorDevice] = []
  ) {
    self.others = others
    self.names = names
    self.booted = booted
  }

  func devices() throws -> [SimulatorDevice] {
    if listFailures > 0 {
      listFailures -= 1
      throw SimctlError(description: "cannot list")
    }
    return names.map {
      SimulatorDevice(
        id: $0.id, name: "\($0.type) \($0.id)", type: $0.type, runtime: "iOS 27.3",
        isBooted: booted.contains($0.id) || booting.contains($0.id))
    } + others
  }

  func screenshot(
    _ request: ScreenshotRequest,
    to file: URL
  ) async throws {
    if request.display == "bad" { throw SimctlError(description: "no such display") }
    if request.display == "slow" { try await stayOpen() }
    let size = request.display == "large" ? 20_000_000 : 0
    try (Data("\(request.simulatorID) \(request.display ?? "main")".utf8) + Data(count: size)).write(
      to: file)
  }

  func log(
    _ request: LogRequest,
    onData: @escaping @Sendable (Data) async throws -> Void
  ) async throws {
    try await onData(Data("first\n".utf8))
    if request.predicate == "bad" { throw SimctlError(description: "bad predicate") }
    if request.past == nil { try await stayOpen() }
    try await onData(Data("last\n".utf8))
  }

  private func stayOpen() async throws {
    openRequests += 1
    defer { openRequests -= 1 }
    try await Task.sleep(for: .seconds(60))
  }

  func boot(_ id: String) async throws {
    if failsToBoot { throw SimctlError(description: "cannot boot") }
    guard !booted.contains(id) else { return }
    // simctl already lists a simulator as running while it boots.
    booting.insert(id)
    try await Task.sleep(for: bootTime)
    booting.remove(id)
    booted.insert(id)
    log.append("boot \(id)")
  }

  func shutDown(_ id: String) async throws {
    if failsToShutDown { throw SimctlError(description: "cannot shut down") }
    try await Task.sleep(for: shutdownTime)
    booted.remove(id)
    booting.remove(id)
    log.append("shutdown \(id)")
  }

  func setBooted(_ ids: Set<String>) { booted = ids }
  func setFailsToBoot(_ value: Bool) { failsToBoot = value }
  func setFailsToShutDown(_ value: Bool) { failsToShutDown = value }
  func setBootTime(_ value: Duration) { bootTime = value }
  func setShutdownTime(_ value: Duration) { shutdownTime = value }
  func failListing(times: Int) { listFailures = times }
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
    await #expect(throws: SimulatorPoolError.noMatch("Watch", in: try await FakeSimulators(phones).devices())) {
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

  @Test func givingUpOneOfTwoRequestsKeepsTheSimulatorForTheOther() async throws {
    let control = FakeSimulators([(id: "A", type: "Phone")])
    await control.setBootTime(.milliseconds(150))
    let pool = pool(control)
    let holder = SimulatorHolder.session(UUID())
    let first = Task { try await pool.take(self.request(nil, holder)) }
    try await eventually { await !control.booting.isEmpty }
    let second = Task { try await pool.take(self.request(nil, holder)) }
    try await Task.sleep(for: .milliseconds(30))
    first.cancel()
    #expect(try await second.value.id == "A")
    #expect(await control.booted == ["A"])
    _ = await first.result
    #expect(try await pool.overview().simulators.first?.availability == .lent(to: holder))
  }

  @Test func givingUpEveryRequestStopsTheBoot() async throws {
    let control = FakeSimulators([(id: "A", type: "Phone")])
    await control.setBootTime(.seconds(30))
    let pool = pool(control)
    let holder = SimulatorHolder.session(UUID())
    let takes = (0..<2).map { _ in Task { try await pool.take(self.request(nil, holder)) } }
    try await eventually { await !control.booting.isEmpty }
    try await Task.sleep(for: .milliseconds(50))
    takes.forEach { $0.cancel() }
    let start = ContinuousClock.now
    for take in takes { _ = await take.result }
    #expect(ContinuousClock.now - start < .seconds(5))
    #expect(try await pool.overview().simulators.first?.availability == .free)
  }

  @Test func aRequestCanBeCancelledAfterItsHolderEnded() async throws {
    let control = FakeSimulators([(id: "A", type: "Phone")])
    await control.setBootTime(.seconds(30))
    let pool = pool(control)
    let holder = SimulatorHolder.session(UUID())
    let taking = Task { try await pool.take(self.request(nil, holder)) }
    try await eventually { await !control.booting.isEmpty }
    await pool.holderEnded(holder)
    taking.cancel()
    let start = ContinuousClock.now
    _ = await taking.result
    #expect(ContinuousClock.now - start < .seconds(5))
  }

  @Test func theNextHolderWaitsForABootAlreadyUnderWay() async throws {
    let control = FakeSimulators([(id: "A", type: "Phone")])
    await control.setBootTime(.milliseconds(100))
    let pool = pool(control)
    let holder = SimulatorHolder.session(UUID())
    let first = Task { try await pool.take(self.request(nil, holder)) }
    try await eventually { await !control.booting.isEmpty }
    let second = Task { try await pool.take(self.request(nil)) }
    await pool.holderEnded(holder)
    #expect(try await second.value.id == "A")
    #expect(await control.booted == ["A"])
    await #expect(throws: SimulatorPoolError.holderEnded) { try await first.value }
  }

  @Test(arguments: [true, false])
  func leavesASimulatorTheUserStartsAfterOursStopped(failsToBoot: Bool) async throws {
    let control = FakeSimulators([(id: "A", type: "Phone")])
    let pool = pool(control, idle: .milliseconds(100))
    await control.setFailsToBoot(failsToBoot)
    if let device = try? await pool.take(request(nil)) {
      await control.setBooted([])
      _ = await pool.release(.device(device.id))
    }
    try await Task.sleep(for: .milliseconds(30))
    await control.setBooted(["A"])
    try await Task.sleep(for: .milliseconds(200))
    #expect(await control.booted == ["A"])
    #expect(try await pool.overview().simulators.first?.availability == .usedOutsideHanger)
  }

  @Test func triesAgainWhenShuttingDownFails() async throws {
    let control = FakeSimulators([(id: "A", type: "Phone")])
    let pool = pool(control, idle: .milliseconds(20))
    let device = try await pool.take(request(nil))
    await control.setFailsToShutDown(true)
    _ = await pool.release(.device(device.id))
    try await Task.sleep(for: .milliseconds(100))
    #expect(try await pool.overview().simulators.first?.availability == .free)
    await control.setFailsToShutDown(false)
    try await eventually { await control.booted.isEmpty }
  }

  @Test func shutDownAllWaitsForOneAlreadyUnderWay() async throws {
    let control = FakeSimulators([(id: "A", type: "Phone")])
    await control.setShutdownTime(.milliseconds(150))
    let pool = pool(control, idle: .milliseconds(10))
    let device = try await pool.take(request(nil))
    _ = await pool.release(.device(device.id))
    try await Task.sleep(for: .milliseconds(60))
    await pool.shutDownAll()
    #expect(await control.booted.isEmpty)
  }

  @Test func shutDownAllStopsASimulatorThatIsStillBooting() async throws {
    let control = FakeSimulators([(id: "A", type: "Phone")])
    await control.setBootTime(.seconds(30))
    let pool = pool(control)
    let taking = Task { try await pool.take(self.request(nil)) }
    try await eventually { await !control.booting.isEmpty }
    await pool.shutDownAll()
    #expect(await control.booting.isEmpty)
    await #expect(throws: (any Error).self) { try await taking.value }
  }

  @Test func oneFailedListingDoesNotEmptyTheQueue() async throws {
    let control = FakeSimulators([(id: "A", type: "Phone")])
    let pool = pool(control)
    let device = try await pool.take(request(nil))
    let waiting = Task { try await pool.take(self.request(nil)) }
    try await eventually { try await pool.overview().waiting.count == 1 }
    await control.failListing(times: 1)
    try await Task.sleep(for: .milliseconds(60))
    _ = await pool.release(.device(device.id))
    #expect(try await waiting.value.id == "A")
    await control.failListing(times: 100)
    await #expect(throws: SimctlError.self) { try await pool.take(self.request(nil)) }
  }

  @Test func anySimulatorMeansAnIPhoneOrIPad() async throws {
    let watch = SimulatorDevice(id: "W", name: "W", type: "W", runtime: "watchOS 27", isBooted: false)
    let control = FakeSimulators([(id: "A", type: "Phone")], others: [watch])
    let pool = pool(control)
    #expect(try await pool.take(request(nil)).id == "A")
    let holder = SimulatorHolder.session(UUID())
    #expect(try await pool.take(request("W", holder)).id == "W")
    #expect(try await pool.take(request(nil, holder)).id == "W")
  }

  @Test func refusesARequestThatArrivesAfterItsSessionEnded() async throws {
    let pool = pool(FakeSimulators(phones))
    let holder = SimulatorHolder.session(UUID())
    await pool.holderEnded(holder)
    await #expect(throws: SimulatorPoolError.holderEnded) {
      try await pool.take(self.request(nil, holder))
    }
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
