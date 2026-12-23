public import Foundation

public enum MemoryPressure: String, Codable, Sendable, CaseIterable {
  case normal
  case warning
  case critical
}

public enum ThermalPressure: String, Codable, Sendable, CaseIterable {
  case nominal
  case fair
  case serious
  case critical
}

public struct SessionUsage: Codable, Sendable, Equatable {
  public var sessionID: UUID
  public var coreUsage: Double
  public var memoryByteCount: Int64

  public init(
    sessionID: UUID,
    coreUsage: Double,
    memoryByteCount: Int64
  ) {
    self.sessionID = sessionID
    self.coreUsage = coreUsage
    self.memoryByteCount = memoryByteCount
  }
}

public struct ResourceSnapshot: Codable, Sendable, Equatable {
  public var coreCount: Int
  public var processorUsage: Double
  public var memoryByteCount: Int64
  public var availableMemoryByteCount: Int64
  public var memoryPressure: MemoryPressure
  public var thermalPressure: ThermalPressure
  public var availableDiskByteCount: Int64?
  public var sessions: [SessionUsage]

  public init(
    coreCount: Int,
    processorUsage: Double,
    memoryByteCount: Int64,
    availableMemoryByteCount: Int64,
    memoryPressure: MemoryPressure = .normal,
    thermalPressure: ThermalPressure = .nominal,
    availableDiskByteCount: Int64?,
    sessions: [SessionUsage] = []
  ) {
    self.coreCount = coreCount
    self.processorUsage = processorUsage
    self.memoryByteCount = memoryByteCount
    self.availableMemoryByteCount = availableMemoryByteCount
    self.memoryPressure = memoryPressure
    self.thermalPressure = thermalPressure
    self.availableDiskByteCount = availableDiskByteCount
    self.sessions = sessions
  }
}

public struct HostResources: Codable, Sendable, Equatable {
  public var host: PairedHost?
  public var isReachable: Bool
  public var resources: ResourceSnapshot?

  public init(
    host: PairedHost?,
    isReachable: Bool = true,
    resources: ResourceSnapshot?
  ) {
    self.host = host
    self.isReachable = isReachable
    self.resources = resources
  }
}
