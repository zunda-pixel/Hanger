import Foundation
import HangerCore

actor ResourceMonitor {
  private static let shortestInterval: Duration = .milliseconds(500)
  private static let longestInterval: Duration = .seconds(10)

  private var last: SystemCounters?

  func snapshot(
    sessions: [UUID: pid_t],
    volume: URL
  ) async throws -> ResourceSnapshot {
    let roots = Set(sessions.values)
    var start = last
    if let age = start?.instant.duration(to: .now),
      age < Self.shortestInterval || age > Self.longestInterval
    {
      start = nil
    }
    if start == nil {
      start = try SystemCounters.read(roots: roots)
      try await Task.sleep(for: Self.shortestInterval)
    }
    let end = try SystemCounters.read(roots: roots)
    last = end
    return Self.snapshot(from: start ?? end, to: end, sessions: sessions, volume: volume)
  }

  static func snapshot(
    from start: SystemCounters,
    to end: SystemCounters,
    sessions: [UUID: pid_t],
    volume: URL
  ) -> ResourceSnapshot {
    let ticks = end.busyTicks &- start.busyTicks
    let busy = Double(ticks.x) + Double(ticks.y) + Double(ticks.z)
    let total = busy + Double(end.idleTicks &- start.idleTicks)
    let elapsed = start.instant.duration(to: end.instant)
    let usage = sessions.map { id, root in
      let members = SystemCounters.members(of: root, in: end.processes)
      let time = processorTime(of: root, members: members, from: start, to: end)
      return SessionUsage(
        sessionID: id, coreUsage: elapsed > .zero ? time / elapsed : 0,
        memoryByteCount: members.reduce(0) { $0 + (end.processes[$1]?.memoryByteCount ?? 0) })
    }
    var volume = volume
    volume.removeAllCachedResourceValues()
    let disk = try? volume.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
    return ResourceSnapshot(
      coreCount: ProcessInfo.processInfo.activeProcessorCount,
      processorUsage: total > 0 ? busy / total : 0,
      memoryByteCount: Int64(ProcessInfo.processInfo.physicalMemory),
      availableMemoryByteCount: end.availableMemoryByteCount,
      memoryPressure: SystemCounters.memoryPressure(),
      thermalPressure: SystemCounters.thermalPressure(),
      availableDiskByteCount: disk?.volumeAvailableCapacityForImportantUsage,
      sessions: usage.sorted { $0.sessionID.uuidString < $1.sessionID.uuidString })
  }

  private static func processorTime(
    of root: pid_t,
    members: Set<pid_t>,
    from start: SystemCounters,
    to end: SystemCounters
  ) -> Duration {
    let used = members.reduce(Duration.zero) { sum, id in
      guard let process = end.processes[id], let now = process.processorTime else { return sum }
      if process.startTicks >= start.ticks { return sum + now }
      guard let before = start.processes[id]?.processorTime else { return sum }
      return sum + max(.zero, now - before)
    }
    let earlier = SystemCounters.members(of: root, in: start.processes)
    let inherited = earlier.reduce(Duration.zero) { sum, id in
      guard let process = start.processes[id], earlier.contains(process.parentID) else {
        return sum
      }
      if let now = end.processes[id], now.startTicks < start.ticks { return sum }
      return sum + (process.processorTime ?? .zero)
    }
    return max(.zero, used - inherited)
  }
}
