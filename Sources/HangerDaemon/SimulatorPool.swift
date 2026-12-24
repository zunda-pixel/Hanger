import Dispatch
import Foundation
import HangerCore

struct SimulatorPoolError: Error, Equatable, CustomStringConvertible {
  let description: String

  static func noMatch(
    _ query: String?,
    in devices: [SimulatorDevice]
  ) -> Self {
    let names = devices.map(\.name).joined(separator: ", ")
    let request = query.map { "No simulator matches “\($0)”." } ?? "There are no simulators."
    return Self(
      description: names.isEmpty
        ? "\(request) Create one in Xcode." : "\(request) Existing simulators: \(names).")
  }

  static func alreadyHolding(_ device: SimulatorDevice) -> Self {
    Self(description: "You already hold \(device.name) (\(device.id)). Release it first.")
  }

  static func notRunning(_ id: String) -> Self {
    Self(description: "No simulator with the UDID \(id) is running.")
  }

  static func unknownProcess(_ id: Int32) -> Self {
    Self(description: "There is no process \(id) to hold the simulator.")
  }

  static let holderEnded = Self(description: "The session or process that asked has ended.")
}

public actor SimulatorPool {
  private struct Grant {
    let device: SimulatorDevice
    let leaseID: UUID
    let takeID: UUID
  }

  private struct Waiter {
    let id: UUID
    let request: SimulatorRequest
    let continuation: CheckedContinuation<Grant, any Error>
  }

  private struct Lease {
    let id = UUID()
    let holder: SimulatorHolder
    var pendingTakes: Set<UUID>
    var isConfirmed = false
  }

  private struct Boot {
    let id: UUID
    let task: Task<Void, Never>
    var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
  }

  private static let maximumListFailures = 3

  private let control: any SimulatorControl
  private let idleTimeout: Duration
  private let pollInterval: Duration

  private var leases: [String: Lease] = [:]
  private var endedSessions: Set<UUID> = []
  private var waiters: [Waiter] = []
  private var bootedHere: Set<String> = []
  private var boots: [String: Boot] = [:]
  private var shutdowns: [String: Task<Void, Never>] = [:]
  private var idleTimers: [String: Task<Void, Never>] = [:]
  private var processWatchers: [Int32: any DispatchSourceProcess] = [:]
  private var poller: Task<Void, Never>?
  private var isAssigning = false
  private var needsAssignment = false
  private var listFailures = 0

  public init() {
    self.init(control: SimctlControl())
  }

  init(
    control: any SimulatorControl,
    idleTimeout: Duration = .seconds(300),
    pollInterval: Duration = .seconds(5)
  ) {
    self.control = control
    self.idleTimeout = idleTimeout
    self.pollInterval = pollInterval
  }

  func overview() async throws -> SimulatorOverview {
    let devices = try await refreshedDevices()
    return SimulatorOverview(
      simulators: devices.map { SimulatorStatus(device: $0, availability: availability(of: $0)) },
      waiting: waiters.map(\.request))
  }

  nonisolated func screenshot(
    _ request: ScreenshotRequest,
    to file: URL
  ) async throws {
    try await requireRunning(request.simulatorID)
    try await control.screenshot(request, to: file)
  }

  nonisolated func log(
    _ request: LogRequest,
    onData: @escaping @Sendable (Data) async throws -> Void
  ) async throws {
    try await requireRunning(request.simulatorID)
    try await control.log(request, onData: onData)
  }

  private nonisolated func requireRunning(_ id: String) async throws {
    guard try await control.devices().contains(where: { $0.id == id && $0.isBooted }) else {
      throw SimulatorPoolError.notRunning(id)
    }
  }

  func take(_ request: SimulatorRequest) async throws -> SimulatorDevice {
    if case .session(let id) = request.holder, endedSessions.contains(id) {
      throw SimulatorPoolError.holderEnded
    }
    try watch(request.holder)
    let id = UUID()
    let grant: Grant
    do {
      grant = try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
          if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
          } else {
            waiters.append(Waiter(id: id, request: request, continuation: continuation))
            startAssigning()
          }
        }
      } onCancel: {
        Task { await self.abandon(id) }
      }
    } catch {
      stopWatchingIfUnused(request.holder)
      throw error
    }

    let device = grant.device
    do {
      try Task.checkCancellation()
      try await boot(device.id, for: grant.takeID)
      try Task.checkCancellation()
    } catch {
      finishTake(grant, succeeded: false)
      throw error
    }
    guard leases[device.id]?.id == grant.leaseID else { throw SimulatorPoolError.holderEnded }
    finishTake(grant, succeeded: true)
    return SimulatorDevice(
      id: device.id, name: device.name, type: device.type, runtime: device.runtime, isBooted: true)
  }

  func release(_ release: SimulatorRelease) -> [String] {
    let ids: [String]
    switch release {
    case .device(let id):
      ids = leases.keys.filter { $0.caseInsensitiveCompare(id) == .orderedSame }
    case .heldBy(let holder):
      ids = leases.filter { $0.value.holder == holder }.map(\.key)
    }
    ids.forEach(endLease)
    return ids
  }

  func holderEnded(_ holder: SimulatorHolder) {
    if case .session(let id) = holder { endedSessions.insert(id) }
    for waiter in waiters where waiter.request.holder == holder {
      waiter.continuation.resume(throwing: SimulatorPoolError.holderEnded)
    }
    waiters.removeAll { $0.request.holder == holder }
    _ = release(.heldBy(holder))
    stopWatchingIfUnused(holder)
  }

  func shutDownAll() async {
    let holders = leases.values.map(\.holder) + waiters.map(\.request.holder)
    for holder in Set(holders) { holderEnded(holder) }
    for boot in boots.values {
      boot.task.cancel()
      await boot.task.value
    }
    for _ in 0..<2 {
      await withTaskGroup { group in
        for id in bootedHere { group.addTask { await self.shutDown(id) } }
      }
    }
    idleTimers.values.forEach { $0.cancel() }
    idleTimers = [:]
  }

  private func availability(of device: SimulatorDevice) -> SimulatorAvailability {
    if let lease = leases[device.id] { return .lent(to: lease.holder) }
    return device.isBooted && !bootedHere.contains(device.id) ? .usedOutsideHanger : .free
  }

  private func isIdle(_ id: String) -> Bool {
    leases[id] == nil && boots[id] == nil && shutdowns[id] == nil
  }

  private func refreshedDevices() async throws -> [SimulatorDevice] {
    let candidates = bootedHere.filter(isIdle)
    let devices = try await control.devices()
    let running = Set(devices.filter(\.isBooted).map(\.id))
    for id in candidates where !running.contains(id) && isIdle(id) { forget(id) }
    return devices
  }

  private func forget(_ id: String) {
    bootedHere.remove(id)
    idleTimers.removeValue(forKey: id)?.cancel()
  }

  private func startAssigning() {
    needsAssignment = true
    guard !isAssigning else { return }
    isAssigning = true
    Task {
      while needsAssignment {
        needsAssignment = false
        await assign()
      }
      isAssigning = false
      updatePoller()
    }
  }

  private func assign() async {
    let devices: [SimulatorDevice]
    do {
      devices = try await refreshedDevices()
      listFailures = 0
    } catch {
      listFailures += 1
      if listFailures >= Self.maximumListFailures {
        waiters.forEach { $0.continuation.resume(throwing: error) }
        waiters = []
        listFailures = 0
      }
      return
    }
    for waiter in waiters {
      guard let result = grant(waiter, from: devices) else { continue }
      waiters.removeAll { $0.id == waiter.id }
      waiter.continuation.resume(with: result)
    }
  }

  private func grant(
    _ waiter: Waiter,
    from devices: [SimulatorDevice]
  ) -> Result<Grant, any Error>? {
    let request = waiter.request
    if let held = devices.first(where: { leases[$0.id]?.holder == request.holder }),
      let lease = leases[held.id]
    {
      guard held.matches(request.device) else {
        return .failure(SimulatorPoolError.alreadyHolding(held))
      }
      leases[held.id]?.pendingTakes.insert(waiter.id)
      return .success(Grant(device: held, leaseID: lease.id, takeID: waiter.id))
    }
    let candidates = devices.filter {
      request.device == nil ? $0.runtime.hasPrefix("iOS") : $0.matches(request.device)
    }
    guard !candidates.isEmpty else {
      return .failure(SimulatorPoolError.noMatch(request.device, in: devices))
    }
    let free = candidates.filter { availability(of: $0) == .free && shutdowns[$0.id] == nil }
    guard let device = free.first(where: \.isBooted) ?? free.first else { return nil }
    let lease = Lease(holder: request.holder, pendingTakes: [waiter.id])
    leases[device.id] = lease
    bootedHere.insert(device.id)
    idleTimers.removeValue(forKey: device.id)?.cancel()
    return .success(Grant(device: device, leaseID: lease.id, takeID: waiter.id))
  }

  private func finishTake(
    _ grant: Grant,
    succeeded: Bool
  ) {
    let id = grant.device.id
    guard var lease = leases[id], lease.id == grant.leaseID,
      lease.pendingTakes.remove(grant.takeID) != nil
    else { return }
    if succeeded { lease.isConfirmed = true }
    leases[id] = lease
    if lease.pendingTakes.isEmpty, !lease.isConfirmed { endLease(id) }
  }

  private func boot(
    _ id: String,
    for takeID: UUID
  ) async throws {
    if boots[id] == nil {
      let bootID = UUID()
      let task = Task {
        let result: Result<Void, any Error>
        do {
          result = .success(try await control.boot(id))
        } catch {
          result = .failure(error)
        }
        finishBoot(id, bootID: bootID, result: result)
      }
      boots[id] = Boot(id: bootID, task: task)
    }
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        boots[id]?.waiters[takeID] = continuation
        if Task.isCancelled { stopWaitingForBoot(id, takeID: takeID) }
      }
    } onCancel: {
      Task { await self.stopWaitingForBoot(id, takeID: takeID) }
    }
  }

  private func stopWaitingForBoot(
    _ id: String,
    takeID: UUID
  ) {
    guard let waiter = boots[id]?.waiters.removeValue(forKey: takeID) else { return }
    waiter.resume(throwing: CancellationError())
    if boots[id]?.waiters.isEmpty == true { boots.removeValue(forKey: id)?.task.cancel() }
  }

  private func finishBoot(
    _ id: String,
    bootID: UUID,
    result: Result<Void, any Error>
  ) {
    if boots[id]?.id == bootID {
      boots.removeValue(forKey: id)?.waiters.values.forEach { $0.resume(with: result) }
    }
    if leases[id] == nil { startAssigning() }
  }

  private func updatePoller() {
    if waiters.isEmpty {
      poller?.cancel()
      poller = nil
    } else if poller == nil {
      poller = Task { [pollInterval] in
        while !Task.isCancelled {
          try? await Task.sleep(for: pollInterval)
          if !Task.isCancelled { startAssigning() }
        }
      }
    }
  }

  private func abandon(_ id: UUID) {
    guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
    waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    updatePoller()
  }

  private func endLease(_ id: String) {
    guard let lease = leases.removeValue(forKey: id) else { return }
    stopWatchingIfUnused(lease.holder)
    startIdleTimer(id)
    startAssigning()
  }

  private func startIdleTimer(_ id: String) {
    idleTimers[id]?.cancel()
    idleTimers[id] = Task { [idleTimeout] in
      try? await Task.sleep(for: idleTimeout)
      if !Task.isCancelled { await shutDown(id) }
    }
  }

  private func shutDown(_ id: String) async {
    if let running = shutdowns[id] { return await running.value }
    guard leases[id] == nil, bootedHere.contains(id) else { return }
    idleTimers[id] = nil
    let task = Task {
      try? await control.shutDown(id)
      let devices = try? await control.devices()
      let isStopped = devices.map { !$0.contains { $0.id == id && $0.isBooted } } ?? false
      shutdowns[id] = nil
      if isStopped { forget(id) } else { startIdleTimer(id) }
      startAssigning()
    }
    shutdowns[id] = task
    await task.value
  }

  private func watch(_ holder: SimulatorHolder) throws {
    guard case .process(let id) = holder, processWatchers[id] == nil else { return }
    let watcher = ProcessWatcher.watch(id) { [weak self] in
      Task { await self?.holderEnded(holder) }
    }
    guard let watcher else { throw SimulatorPoolError.unknownProcess(id) }
    processWatchers[id] = watcher
  }

  private func stopWatchingIfUnused(_ holder: SimulatorHolder) {
    guard case .process(let id) = holder,
      !leases.values.contains(where: { $0.holder == holder }),
      !waiters.contains(where: { $0.request.holder == holder })
    else { return }
    processWatchers.removeValue(forKey: id)?.cancel()
  }
}
