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
      _ offset: Duration, idle: UInt32, user: UInt32, time: Duration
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

  @Test func readsThisMac() async throws {
    let id = UUID()
    let snapshot = try await ResourceMonitor().snapshot(sessions: [id: getpid()], volume: volume)
    #expect((0...1).contains(snapshot.processorUsage))
    #expect((1..<snapshot.memoryByteCount).contains(snapshot.availableMemoryByteCount))
    #expect(snapshot.availableDiskByteCount > 0)
    #expect((snapshot.sessions.first?.memoryByteCount ?? 0) > 1_000_000)
  }
}
