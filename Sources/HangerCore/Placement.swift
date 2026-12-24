public enum Placement {
  private static let memoryPerCore = 2.0 * 1024 * 1024 * 1024
  private static let lowDiskByteCount: Int64 = 20_000_000_000
  private static let fullDiskByteCount: Int64 = 5_000_000_000
  private static let advantageOfThisMac = 1.0

  public static func best(among hosts: [HostResources]) -> HostResources? {
    hosts.filter { $0.resources != nil }.min { isBetter($0, than: $1) }
  }

  private static func isBetter(
    _ host: HostResources,
    than other: HostResources
  ) -> Bool {
    guard let resources = host.resources, let others = other.resources else { return false }
    let (strain, otherStrain) = (strain(on: resources), Self.strain(on: others))
    if strain != otherStrain { return strain < otherStrain }
    return room(on: host, resources) > room(on: other, others)
  }

  private static func strain(on resources: ResourceSnapshot) -> Int {
    let memory =
      switch resources.memoryPressure {
      case .normal: 0
      case .warning: 1
      case .critical: 2
      }
    let heat =
      switch resources.thermalPressure {
      case .nominal, .fair: 0
      case .serious: 1
      case .critical: 2
      }
    let disk =
      switch resources.availableDiskByteCount {
      case let free? where free < fullDiskByteCount: 2
      case let free? where free < lowDiskByteCount: 1
      default: 0
      }
    return max(memory, heat, disk)
  }

  private static func room(
    on host: HostResources,
    _ resources: ResourceSnapshot
  ) -> Double {
    let cores = Double(resources.coreCount) * (1 - resources.processorUsage)
    let memory = Double(resources.availableMemoryByteCount) / memoryPerCore
    return min(cores, memory) - Double(resources.sessions.count)
      + (host.host == nil ? advantageOfThisMac : 0)
  }
}
