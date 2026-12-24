import Foundation
import HangerCore
import Synchronization
import Testing

@testable import HangerDaemon

@Suite(.timeLimit(.minutes(1))) struct JobQueueTests {
  /// A process that runs until it is stopped, standing in for a build.
  private final class Build {
    let process = Process()
    let job: Job

    init(_ derivedData: String? = nil) throws {
      process.executableURL = URL(filePath: "/bin/sleep")
      process.arguments = ["60"]
      try process.run()
      job = Job(
        processID: process.processIdentifier, tool: "xcodebuild", directory: "/",
        derivedData: derivedData)
    }

    func finish() { process.terminate() }

    deinit { process.terminate() }
  }

  private static func resources(
    cores: Int = 8,
    usage: Double = 0.1,
    gigabytes: Int64 = 16,
    memory: MemoryPressure = .normal,
    heat: ThermalPressure = .nominal
  ) -> ResourceSnapshot {
    ResourceSnapshot(
      coreCount: cores, processorUsage: usage, memoryByteCount: gigabytes << 30,
      availableMemoryByteCount: 1 << 30, memoryPressure: memory, thermalPressure: heat,
      availableDiskByteCount: nil)
  }

  private func queue(_ resources: ResourceSnapshot = resources()) -> JobQueue {
    JobQueue(pollInterval: .milliseconds(10)) { resources }
  }

  private func wait(
    _ queue: JobQueue,
    until condition: (JobOverview) -> Bool
  ) async throws {
    while !condition(await queue.overview) { try await Task.sleep(for: .milliseconds(1)) }
  }

  @Test func leavesRoomForWhatAlreadyRuns() {
    func hasRoom(
      _ count: Int,
      _ resources: ResourceSnapshot
    ) -> Bool { JobQueue.hasRoom(besides: count, on: resources) }
    #expect(hasRoom(1, Self.resources()))
    #expect(!hasRoom(2, Self.resources()))
    #expect(hasRoom(2, Self.resources(cores: 12, gigabytes: 32)))
    #expect(!hasRoom(1, Self.resources(gigabytes: 8)))
    #expect(!hasRoom(1, Self.resources(usage: 0.9)))
    #expect(!hasRoom(1, Self.resources(memory: .warning)))
    #expect(!hasRoom(1, Self.resources(heat: .serious)))
  }

  @Test func alwaysRunsOne() async throws {
    let queue = queue(Self.resources(cores: 2, usage: 1, gigabytes: 4, memory: .critical))
    let (first, second) = (try Build(), try Build())
    try await queue.start(first.job)
    let waiting = Task { [job = second.job] in try await queue.start(job) }
    try await wait(queue) { $0.waiting == [second.job] }
    try await Task.sleep(for: .milliseconds(50))
    #expect(await queue.overview.running == [first.job])
    first.finish()
    try await waiting.value
    #expect(await queue.overview == JobOverview(running: [second.job], waiting: []))
  }

  @Test func startsMoreOnceThereIsRoom() async throws {
    let isBusy = Mutex(true)
    let queue = JobQueue(pollInterval: .milliseconds(10)) {
      Self.resources(usage: isBusy.withLock { $0 } ? 1 : 0)
    }
    let builds = [try Build(), try Build()]
    try await queue.start(builds[0].job)
    let waiting = Task { [job = builds[1].job] in try await queue.start(job) }
    try await wait(queue) { !$0.waiting.isEmpty }
    isBusy.withLock { $0 = false }
    try await waiting.value
    #expect(await queue.overview.running == builds.map(\.job))
  }

  @Test func keepsBuildsWithTheSameDerivedDataApart() async throws {
    let queue = queue()
    let (first, same, other) = (try Build("/a"), try Build("/a"), try Build("/b"))
    try await queue.start(first.job)
    let waiting = Task { [job = same.job] in try await queue.start(job) }
    try await wait(queue) { !$0.waiting.isEmpty }
    // The one behind it has nothing to wait for.
    try await queue.start(other.job)
    #expect(
      await queue.overview == JobOverview(running: [first.job, other.job], waiting: [same.job]))
    other.finish()
    try await wait(queue) { $0.running == [first.job] }
    try await Task.sleep(for: .milliseconds(50))
    #expect(await queue.overview.waiting == [same.job])
    first.finish()
    try await waiting.value
  }

  @Test func forgetsWhoeverStopsWaiting() async throws {
    let queue = queue(Self.resources(cores: 1))
    let (first, cancelled, ended, last) = (try Build(), try Build(), try Build(), try Build())
    try await queue.start(first.job)
    let waiting = [cancelled, ended].map { build in
      Task { [job = build.job] in try await queue.start(job) }
    }
    try await wait(queue) { $0.waiting.count == 2 }
    waiting[0].cancel()
    await #expect(throws: CancellationError.self) { try await waiting[0].value }
    ended.finish()
    await #expect(throws: JobQueueError.processEnded) { try await waiting[1].value }
    first.finish()
    try await queue.start(last.job)
    #expect(await queue.overview == JobOverview(running: [last.job], waiting: []))
  }

  @Test func aProcessWaitsOnlyOnce() async throws {
    let queue = queue(Self.resources(cores: 1))
    let build = try Build("/a")
    try await queue.start(build.job)
    try await queue.start(build.job)
    #expect(await queue.overview.running == [build.job])
    await #expect(throws: JobQueueError.unknownProcess(-1)) {
      try await queue.start(Job(processID: -1, tool: "a", directory: "/"))
    }
  }

  @Test func runsOneAtATimeWhenItCannotMeasure() async throws {
    struct Failure: Error {}
    let queue = JobQueue(pollInterval: .milliseconds(10)) { throw Failure() }
    let (first, second) = (try Build(), try Build())
    try await queue.start(first.job)
    let waiting = Task { [job = second.job] in try await queue.start(job) }
    try await wait(queue) { !$0.waiting.isEmpty }
    first.finish()
    try await waiting.value
  }
}
