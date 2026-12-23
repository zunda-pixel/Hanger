import Darwin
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

  static func unknownProcess(_ id: Int32) -> Self {
    Self(description: "There is no process \(id) to hold the simulator.")
  }

  static let holderEnded = Self(description: "The session or process that asked has ended.")
}

public actor SimulatorPool {
  private struct Waiter {
    let id: UUID
    let request: SimulatorRequest
    let continuation: CheckedContinuation<SimulatorDevice, any Error>
  }

  private let control: any SimulatorControl
  private let idleTimeout: Duration
  private let pollInterval: Duration

  private var leases: [String: SimulatorHolder] = [:]
  private var waiters: [Waiter] = []
  private var bootedHere: Set<String> = []
  private var shuttingDown: Set<String> = []
  private var idleTimers: [String: Task<Void, Never>] = [:]
  private var processWatchers: [Int32: any DispatchSourceProcess] = [:]
  private var poller: Task<Void, Never>?
  private var isAssigning = false
  private var needsAssignment = false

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

  func take(_ request: SimulatorRequest) async throws -> SimulatorDevice {
    let devices = try await refreshedDevices()
    guard devices.contains(where: { $0.matches(request.device) }) else {
      throw SimulatorPoolError.noMatch(request.device, in: devices)
    }
    try watch(request.holder)

    let id = UUID()
    let device: SimulatorDevice
    do {
      device = try await withTaskCancellationHandler {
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

    do {
      try Task.checkCancellation()
      if !device.isBooted {
        bootedHere.insert(device.id)
        try await control.boot(device.id)
        try Task.checkCancellation()
      }
    } catch {
      if leases[device.id] == request.holder { endLease(device.id) }
      throw error
    }
    guard leases[device.id] == request.holder else { throw SimulatorPoolError.holderEnded }
    return SimulatorDevice(
      id: device.id, name: device.name, type: device.type, runtime: device.runtime, isBooted: true)
  }

  func release(_ release: SimulatorRelease) -> [String] {
    let ids: [String]
    switch release {
    case .device(let id):
      ids = leases.keys.filter { $0.caseInsensitiveCompare(id) == .orderedSame }
    case .heldBy(let holder):
      ids = leases.filter { $0.value == holder }.map(\.key)
    }
    ids.forEach(endLease)
    return ids
  }

  func holderEnded(_ holder: SimulatorHolder) {
    for waiter in waiters where waiter.request.holder == holder {
      waiter.continuation.resume(throwing: SimulatorPoolError.holderEnded)
    }
    waiters.removeAll { $0.request.holder == holder }
    _ = release(.heldBy(holder))
    stopWatchingIfUnused(holder)
  }

  func shutDownAll() async {
    for holder in Set(leases.values).union(waiters.map(\.request.holder)) { holderEnded(holder) }
    idleTimers.values.forEach { $0.cancel() }
    idleTimers = [:]
    let ids = bootedHere.subtracting(shuttingDown)
    await withTaskGroup { group in
      for id in ids { group.addTask { await self.shutDown(id) } }
    }
  }

  private func availability(of device: SimulatorDevice) -> SimulatorAvailability {
    if let holder = leases[device.id] { return .lent(to: holder) }
    return device.isBooted && !bootedHere.contains(device.id) ? .usedOutsideHanger : .free
  }

  private func refreshedDevices() async throws -> [SimulatorDevice] {
    let candidates = bootedHere.filter { leases[$0] == nil && !shuttingDown.contains($0) }
    let devices = try await control.devices()
    let running = Set(devices.filter(\.isBooted).map(\.id))
    for id in candidates where !running.contains(id) && leases[id] == nil {
      bootedHere.remove(id)
      idleTimers.removeValue(forKey: id)?.cancel()
    }
    return devices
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
    guard !waiters.isEmpty else { return }
    let devices: [SimulatorDevice]
    do {
      devices = try await refreshedDevices()
    } catch {
      waiters.forEach { $0.continuation.resume(throwing: error) }
      waiters = []
      return
    }
    for waiter in waiters {
      let request = waiter.request
      let result: Result<SimulatorDevice, any Error>
      if let held = devices.first(where: { leases[$0.id] == request.holder }) {
        result =
          held.matches(request.device)
          ? .success(held) : .failure(SimulatorPoolError.alreadyHolding(held))
      } else if let device = bestFree(for: request, in: devices) {
        leases[device.id] = request.holder
        idleTimers.removeValue(forKey: device.id)?.cancel()
        result = .success(device)
      } else {
        continue
      }
      waiters.removeAll { $0.id == waiter.id }
      waiter.continuation.resume(with: result)
    }
  }

  private func bestFree(
    for request: SimulatorRequest,
    in devices: [SimulatorDevice]
  ) -> SimulatorDevice? {
    let free = devices.filter {
      $0.matches(request.device) && availability(of: $0) == .free && !shuttingDown.contains($0.id)
    }
    return free.first(where: \.isBooted) ?? free.first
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
    guard let holder = leases.removeValue(forKey: id) else { return }
    stopWatchingIfUnused(holder)
    if bootedHere.contains(id) {
      idleTimers[id]?.cancel()
      idleTimers[id] = Task { [idleTimeout] in
        try? await Task.sleep(for: idleTimeout)
        if !Task.isCancelled { await shutDown(id) }
      }
    }
    startAssigning()
  }

  private func shutDown(_ id: String) async {
    guard leases[id] == nil, bootedHere.contains(id), shuttingDown.insert(id).inserted else {
      return
    }
    idleTimers[id] = nil
    try? await control.shutDown(id)
    shuttingDown.remove(id)
    bootedHere.remove(id)
    startAssigning()
  }

  private func watch(_ holder: SimulatorHolder) throws {
    guard case .process(let id) = holder, processWatchers[id] == nil else { return }
    guard id > 0, kill(id, 0) == 0 || errno == EPERM else {
      throw SimulatorPoolError.unknownProcess(id)
    }
    let source = DispatchSource.makeProcessSource(identifier: id, eventMask: .exit, queue: .global())
    source.setEventHandler { [weak self] in
      Task { await self?.holderEnded(holder) }
    }
    source.activate()
    processWatchers[id] = source
  }

  private func stopWatchingIfUnused(_ holder: SimulatorHolder) {
    guard case .process(let id) = holder,
      !leases.values.contains(holder), !waiters.contains(where: { $0.request.holder == holder })
    else { return }
    processWatchers.removeValue(forKey: id)?.cancel()
  }
}
