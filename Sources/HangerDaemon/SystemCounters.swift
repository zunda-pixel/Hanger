import Darwin
import Foundation
import HangerCore

struct ProcessCounters: Sendable, Equatable {
  var parentID: pid_t
  var sessionID: pid_t
  var startTicks: UInt64 = 0
  var processorTime: Duration?
  var memoryByteCount: Int64 = 0
}

struct SystemCounters: Sendable {
  var instant = ContinuousClock.now
  var ticks = mach_absolute_time()
  var idleTicks: UInt32
  var busyTicks: SIMD3<UInt32>
  var availableMemoryByteCount: Int64
  var processes: [pid_t: ProcessCounters]

  static func read(roots: Set<pid_t>) throws -> SystemCounters {
    let (idle, busy) = try processorTicks()
    return SystemCounters(
      idleTicks: idle, busyTicks: busy, availableMemoryByteCount: try availableMemory(),
      processes: roots.isEmpty ? [:] : processes(of: roots))
  }

  static func members(
    of root: pid_t,
    in processes: [pid_t: ProcessCounters]
  ) -> Set<pid_t> {
    let children = Dictionary(grouping: processes.keys) { processes[$0]?.parentID ?? 0 }
    var members: Set<pid_t> = []
    var pending = [root] + processes.filter { $0.value.sessionID == root }.map(\.key)
    while let process = pending.popLast() {
      guard processes[process] != nil, members.insert(process).inserted else { continue }
      pending += children[process] ?? []
    }
    return members
  }

  static func memoryPressure() -> MemoryPressure {
    var level: Int32 = 0
    var size = MemoryLayout<Int32>.size
    unsafe sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0)
    return switch level {
    case 4...: .critical
    case 2...: .warning
    default: .normal
    }
  }

  static func thermalPressure() -> ThermalPressure {
    switch ProcessInfo.processInfo.thermalState {
    case .nominal: .nominal
    case .fair: .fair
    case .serious: .serious
    case .critical: .critical
    @unknown default: .critical
    }
  }

  private static func processorTicks() throws -> (idle: UInt32, busy: SIMD3<UInt32>) {
    var load = host_cpu_load_info()
    try unsafe readHostStatistics(into: &load) {
      unsafe host_statistics64($0, HOST_CPU_LOAD_INFO, $1, $2)
    }
    let ticks = load.cpu_ticks
    return (ticks.2, SIMD3(ticks.0, ticks.1, ticks.3))
  }

  private static func availableMemory() throws -> Int64 {
    var memory = vm_statistics64()
    try unsafe readHostStatistics(into: &memory) {
      unsafe host_statistics64($0, HOST_VM_INFO64, $1, $2)
    }
    let pages =
      Int64(memory.free_count) - Int64(memory.speculative_count)
      + Int64(memory.external_page_count)
      + Int64(memory.purgeable_count)
    return pages * Int64(getpagesize())
  }

  private static func readHostStatistics<Value>(
    into value: inout Value,
    _ read: (host_t, host_info64_t, UnsafeMutablePointer<mach_msg_type_number_t>) -> kern_return_t
  ) throws {
    let capacity = MemoryLayout<Value>.size / MemoryLayout<integer_t>.size
    var count = mach_msg_type_number_t(capacity)
    let host = mach_host_self()
    defer { _ = unsafe mach_port_deallocate(mach_task_self_, host) }
    let result = withUnsafeMutablePointer(to: &value) { pointer in
      unsafe pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
        unsafe read(host, $0, &count)
      }
    }
    guard result == KERN_SUCCESS else {
      throw ResourceError(description: "The system's load could not be read (\(result)).")
    }
  }

  private static func processes(of roots: Set<pid_t>) -> [pid_t: ProcessCounters] {
    var ids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
    let capacity = Int32(ids.count * MemoryLayout<pid_t>.size)
    let count = unsafe proc_listallpids(&ids, capacity)
    var processes: [pid_t: ProcessCounters] = [:]
    for id in ids.prefix(max(0, Int(count))) where id > 0 {
      var info = proc_bsdshortinfo()
      let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
      guard unsafe proc_pidinfo(id, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size else {
        continue
      }
      processes[id] = ProcessCounters(
        parentID: pid_t(info.pbsi_ppid), sessionID: getsid(id))
    }
    let members = roots.reduce(into: Set<pid_t>()) {
      $0.formUnion(Self.members(of: $1, in: processes))
    }
    for id in members {
      var usage = rusage_info_v4()
      let result = withUnsafeMutablePointer(to: &usage) { pointer in
        unsafe pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
          unsafe proc_pid_rusage(id, RUSAGE_INFO_V4, $0)
        }
      }
      guard result == 0 else { continue }
      processes[id]?.startTicks = usage.ri_proc_start_abstime
      processes[id]?.processorTime = duration(
        ofTicks: usage.ri_user_time + usage.ri_system_time + usage.ri_child_user_time
          + usage.ri_child_system_time)
      processes[id]?.memoryByteCount = Int64(usage.ri_phys_footprint)
    }
    return processes
  }

  private static let timebase = {
    var timebase = mach_timebase_info()
    unsafe mach_timebase_info(&timebase)
    return timebase
  }()

  private static func duration(ofTicks ticks: UInt64) -> Duration {
    .nanoseconds(Double(ticks) * Double(timebase.numer) / Double(timebase.denom))
  }
}

struct ResourceError: Error, CustomStringConvertible {
  let description: String
}
