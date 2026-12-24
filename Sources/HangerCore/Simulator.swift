public import Foundation

public struct SimulatorDevice: Codable, Sendable, Identifiable, Equatable {
  public let id: String
  public let name: String
  public let type: String
  public let runtime: String
  public let isBooted: Bool

  public init(
    id: String,
    name: String,
    type: String,
    runtime: String,
    isBooted: Bool
  ) {
    self.id = id
    self.name = name
    self.type = type
    self.runtime = runtime
    self.isBooted = isBooted
  }

  public func matches(_ query: String?) -> Bool {
    guard let query else { return true }
    return [id, name, type].contains { $0.caseInsensitiveCompare(query) == .orderedSame }
  }
}

public enum SimulatorHolder: Codable, Sendable, Hashable {
  case session(UUID)
  case process(Int32)
}

public struct SimulatorRequest: Codable, Sendable, Equatable {
  public var device: String?
  public var holder: SimulatorHolder

  public init(
    device: String?,
    holder: SimulatorHolder
  ) {
    self.device = device
    self.holder = holder
  }
}

public enum SimulatorRelease: Codable, Sendable, Equatable {
  case device(String)
  case heldBy(SimulatorHolder)
}

public enum SimulatorAvailability: Codable, Sendable, Equatable {
  case free
  case lent(to: SimulatorHolder)
  case usedOutsideHanger
}

public struct SimulatorStatus: Codable, Sendable, Equatable {
  public let device: SimulatorDevice
  public let availability: SimulatorAvailability

  public init(
    device: SimulatorDevice,
    availability: SimulatorAvailability
  ) {
    self.device = device
    self.availability = availability
  }
}

public struct SimulatorOverview: Codable, Sendable, Equatable {
  public let simulators: [SimulatorStatus]
  public let waiting: [SimulatorRequest]

  public init(
    simulators: [SimulatorStatus],
    waiting: [SimulatorRequest]
  ) {
    self.simulators = simulators
    self.waiting = waiting
  }
}
