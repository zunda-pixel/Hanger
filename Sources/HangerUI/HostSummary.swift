import Foundation
import HangerCore

struct HostSummary: Equatable, Identifiable {
  enum Level: Equatable {
    case normal
    case warning
    case critical
  }

  struct Meter: Equatable {
    var title: String
    var value: Double
    var text: String
    var level: Level
  }

  struct Load: Equatable {
    var processor: Meter
    var memory: Meter
    var disk: String
    var temperature: String
    var temperatureLevel: Level
    var sessions: String
  }

  static let localID = "local"

  let id: String
  let name: String
  let status: String
  let isReachable: Bool
  let load: Load?

  init(_ host: HostResources) {
    id = host.host?.id ?? Self.localID
    name = host.host?.name ?? "This Mac"
    isReachable = host.isReachable
    guard let resources = host.resources else {
      status =
        host.isReachable
        ? "Did not report its load. Update Hanger on \(name) if it is older." : "Offline"
      load = nil
      return
    }
    let count = resources.sessions.count
    status = count == 1 ? "1 session" : "\(count.formatted()) sessions"
    load = Load(resources, sessions: status)
  }
}

extension HostSummary.Load {
  fileprivate init(
    _ resources: ResourceSnapshot,
    sessions: String
  ) {
    let usage = resources.processorUsage.formatted(.percent.precision(.fractionLength(0)))
    processor = HostSummary.Meter(
      title: "Processor", value: resources.processorUsage,
      text: "\(usage) of \(resources.coreCount.formatted()) cores", level: .normal)
    let used = resources.memoryByteCount - resources.availableMemoryByteCount
    let free = resources.availableMemoryByteCount.formatted(.byteCount(style: .memory))
    let total = resources.memoryByteCount.formatted(.byteCount(style: .memory))
    let shortage =
      switch resources.memoryPressure {
      case .normal: ""
      case .warning: ", running short"
      case .critical: ", critically short"
      }
    memory = HostSummary.Meter(
      title: "Memory",
      value: resources.memoryByteCount > 0
        ? Double(used) / Double(resources.memoryByteCount) : 0,
      text: "\(free) free of \(total)\(shortage)",
      level: HostSummary.Level(resources.memoryPressure))
    disk =
      resources.availableDiskByteCount.map { "\($0.formatted(.byteCount(style: .file))) free" }
      ?? "Unknown"
    (temperature, temperatureLevel) =
      switch resources.thermalPressure {
      case .nominal: ("Normal", .normal)
      case .fair: ("Warm", .normal)
      case .serious: ("Hot", .warning)
      case .critical: ("Too hot", .critical)
      }
    self.sessions = sessions
  }
}

extension HostSummary.Level {
  fileprivate init(_ pressure: MemoryPressure) {
    self =
      switch pressure {
      case .normal: .normal
      case .warning: .warning
      case .critical: .critical
      }
  }
}
