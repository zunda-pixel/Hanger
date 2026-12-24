import Darwin
import Foundation
import HangerCore
import Testing

@testable import HangerDaemon

@Suite struct ResourceMonitorTests {
  private let volume = URL(filePath: "/")

  @Test func findsEverythingASessionStarted() {
    let processes: [pid_t: ProcessCounters] = [
      1: .init(parentID: 0, sessionID: 1),
      10: .init(parentID: 5, sessionID: 10),
      11: .init(parentID: 10, sessionID: 10),
      // Left its parent, but not the terminal session.
      12: .init(parentID: 1, sessionID: 10),
      // Left the terminal session, but not its parent.
      13: .init(parentID: 11, sessionID: 13),
      20: .init(parentID: 5, sessionID: 20),
    ]
    #expect(SystemCounters.members(of: 10, in: processes) == [10, 11, 12, 13])
    #expect(SystemCounters.members(of: 99, in: processes).isEmpty)
  }

  @Test func measuresUseBetweenTwoReadings() {
    let id = UUID()
    let now = ContinuousClock.now
    func counters(
      _ offset: Duration,
      idle: UInt32,
      user: UInt32,
      time: Duration
    ) -> SystemCounters {
      SystemCounters(
        instant: now + offset, idleTicks: idle, busyTicks: SIMD3(user, 1, 1),
        availableMemoryByteCount: 7,
        processes: [10: .init(parentID: 1, sessionID: 10, processorTime: time, memoryByteCount: 5)])
    }
    // The system's counters wrap around after a few weeks.
    let snapshot = ResourceMonitor.snapshot(
      from: counters(.zero, idle: 1000, user: UInt32.max - 9, time: .seconds(3)),
      to: counters(.seconds(2), idle: 1150, user: 40, time: .seconds(6)),
      sessions: [id: 10], volume: volume)
    #expect(snapshot.processorUsage == 0.25)
    #expect(snapshot.availableMemoryByteCount == 7)
    #expect(snapshot.sessions == [SessionUsage(sessionID: id, coreUsage: 1.5, memoryByteCount: 5)])
  }

  @Test func countsProcessesThatStartedBetweenReadings() {
    let id = UUID()
    let now = ContinuousClock.now
    func counters(
      _ offset: Duration,
      ticks: UInt64,
      processes: [pid_t: ProcessCounters]
    ) -> SystemCounters {
      SystemCounters(
        instant: now + offset, ticks: ticks, idleTicks: 0, busyTicks: .zero,
        availableMemoryByteCount: 0, processes: processes)
    }
    let snapshot = ResourceMonitor.snapshot(
      from: counters(
        .zero, ticks: 100,
        processes: [
          10: .init(parentID: 1, sessionID: 10, startTicks: 1, processorTime: .seconds(50)),
          11: .init(parentID: 10, sessionID: 10),
          12: .init(parentID: 1, sessionID: 9, startTicks: 2, processorTime: .seconds(90)),
        ]),
      to: counters(
        .seconds(10), ticks: 200,
        processes: [
          10: .init(parentID: 1, sessionID: 10, startTicks: 1, processorTime: .seconds(51)),
          // Was there before, but could not be measured.
          11: .init(parentID: 10, sessionID: 10, startTicks: 3, processorTime: .seconds(70)),
          // Took over the number of a process that ended.
          12: .init(parentID: 10, sessionID: 10, startTicks: 150, processorTime: .seconds(2)),
          13: .init(parentID: 10, sessionID: 10, startTicks: 160, processorTime: .seconds(4)),
        ]),
      sessions: [id: 10], volume: volume)
    #expect(snapshot.sessions.first?.coreUsage == 0.7)
  }

  @Test func countsTheWorkOfAChildOnlyOnceAfterItEnds() {
    let id = UUID()
    let now = ContinuousClock.now
    let start = SystemCounters(
      instant: now, ticks: 100, idleTicks: 0, busyTicks: .zero, availableMemoryByteCount: 0,
      processes: [
        10: .init(parentID: 1, sessionID: 10, startTicks: 1, processorTime: .seconds(1)),
        11: .init(parentID: 10, sessionID: 10, startTicks: 2, processorTime: .seconds(60)),
        // Its time goes to launchd, not to the session.
        12: .init(parentID: 1, sessionID: 10, startTicks: 2, processorTime: .seconds(80)),
      ])
    let end = SystemCounters(
      instant: now + .seconds(10), ticks: 200, idleTicks: 0, busyTicks: .zero,
      availableMemoryByteCount: 0,
      processes: [10: .init(parentID: 1, sessionID: 10, startTicks: 1, processorTime: .seconds(66))]
    )
    let snapshot = ResourceMonitor.snapshot(
      from: start, to: end, sessions: [id: 10], volume: volume)
    #expect(snapshot.sessions.first?.coreUsage == 0.5)
  }

  @Test(arguments: [
    "while :; do :; done",
    // Every process is gone before it can be measured.
    "while :; do /bin/sh -c 'i=0; while [ $i -lt 9999 ]; do i=$((i+1)); done'; done",
  ])
  func seesWorkThatStartedAfterTheLastReading(_ script: String) async throws {
    let monitor = ResourceMonitor()
    _ = try await monitor.snapshot(sessions: [:], volume: volume)
    let process = Process()
    process.executableURL = URL(filePath: "/bin/sh")
    process.arguments = ["-c", script]
    try process.run()
    defer { process.terminate() }
    try await Task.sleep(for: .seconds(1))
    let id = UUID()
    let snapshot = try await monitor.snapshot(
      sessions: [id: process.processIdentifier], volume: volume)
    #expect((snapshot.sessions.first?.coreUsage ?? 0) > 0.2)
  }

  @Test func readsThisMac() async throws {
    let id = UUID()
    let snapshot = try await ResourceMonitor().snapshot(sessions: [id: getpid()], volume: volume)
    #expect((0...1).contains(snapshot.processorUsage))
    #expect((1..<snapshot.memoryByteCount).contains(snapshot.availableMemoryByteCount))
    #expect((snapshot.availableDiskByteCount ?? 0) > 0)
    #expect((snapshot.sessions.first?.memoryByteCount ?? 0) > 1_000_000)
  }
}
