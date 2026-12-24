import Dispatch
import Foundation
import HangerCore

struct JobQueueError: Error, Equatable, CustomStringConvertible {
  let description: String

  static func unknownProcess(_ id: Int32) -> Self {
    Self(description: "There is no process \(id) to run the job.")
  }

  static let processEnded = Self(description: "The process that asked has ended.")
}

public actor JobQueue {
  private struct Waiter {
    let id: UUID
    let job: Job
    let continuation: CheckedContinuation<Void, any Error>
  }

  private let pollInterval: Duration
  private let measure: @Sendable () async throws -> ResourceSnapshot

  private var running: [Job] = []
  private var waiters: [Waiter] = []
  private var processWatchers: [Int32: any DispatchSourceProcess] = [:]
  private var poller: Task<Void, Never>?
  private var isAdmitting = false
  private var needsAdmission = false

  init(
    pollInterval: Duration = .seconds(2),
    measure: @escaping @Sendable () async throws -> ResourceSnapshot
  ) {
    self.pollInterval = pollInterval
    self.measure = measure
  }

  var overview: JobOverview {
    JobOverview(running: running, waiting: waiters.map(\.job))
  }

  func start(_ job: Job) async throws {
    if running.contains(where: { $0.processID == job.processID }) { return }
    try watch(job.processID)
    let id = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        waiters.append(Waiter(id: id, job: job, continuation: continuation))
        if Task.isCancelled { abandon(id) } else { startAdmitting() }
      }
    } onCancel: {
      Task { await self.abandon(id) }
    }
  }

  static func hasRoom(
    besides runningCount: Int,
    on resources: ResourceSnapshot
  ) -> Bool {
    let isStrained =
      resources.memoryPressure != .normal
      || [.serious, .critical].contains(resources.thermalPressure)
      || resources.processorUsage > maximumProcessorUsage
    let byCores = resources.coreCount / coresPerJob
    let byMemory = Int(resources.memoryByteCount / memoryPerJob)
    return !isStrained && runningCount < min(byCores, byMemory)
  }

  private static let coresPerJob = 4
  private static let memoryPerJob: Int64 = 8 << 30
  private static let maximumProcessorUsage = 0.8

  private func startAdmitting() {
    needsAdmission = true
    guard !isAdmitting else { return }
    isAdmitting = true
    Task {
      while needsAdmission {
        needsAdmission = false
        await admit()
      }
      isAdmitting = false
      updatePoller()
    }
  }

  private func admit() async {
    if running.isEmpty { admitNext() }
    guard nextIndex != nil else { return }
    guard let resources = try? await measure(),
      running.isEmpty || Self.hasRoom(besides: running.count, on: resources)
    else { return }
    admitNext()
  }

  private var nextIndex: Int? {
    waiters.firstIndex { waiter in
      waiter.job.derivedData.map { path in !running.contains { $0.derivedData == path } } ?? true
    }
  }

  private func admitNext() {
    guard let index = nextIndex else { return }
    let waiter = waiters.remove(at: index)
    running.append(waiter.job)
    waiter.continuation.resume()
  }

  private func updatePoller() {
    if waiters.isEmpty {
      poller?.cancel()
      poller = nil
    } else if poller == nil {
      poller = Task { [pollInterval] in
        while !Task.isCancelled {
          try? await Task.sleep(for: pollInterval)
          if !Task.isCancelled { startAdmitting() }
        }
      }
    }
  }

  private func abandon(_ id: UUID) {
    guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
    let waiter = waiters.remove(at: index)
    waiter.continuation.resume(throwing: CancellationError())
    stopWatchingIfUnused(waiter.job.processID)
    updatePoller()
  }

  private func processEnded(_ id: Int32) {
    running.removeAll { $0.processID == id }
    for waiter in waiters where waiter.job.processID == id {
      waiter.continuation.resume(throwing: JobQueueError.processEnded)
    }
    waiters.removeAll { $0.job.processID == id }
    stopWatchingIfUnused(id)
    startAdmitting()
  }

  private func watch(_ id: Int32) throws {
    guard processWatchers[id] == nil else { return }
    let watcher = ProcessWatcher.watch(id) { [weak self] in
      Task { await self?.processEnded(id) }
    }
    guard let watcher else { throw JobQueueError.unknownProcess(id) }
    processWatchers[id] = watcher
  }

  private func stopWatchingIfUnused(_ id: Int32) {
    guard !(running + waiters.map(\.job)).contains(where: { $0.processID == id }) else { return }
    processWatchers.removeValue(forKey: id)?.cancel()
  }
}
