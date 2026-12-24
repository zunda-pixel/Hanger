public struct ScreenshotRequest: Codable, Sendable, Equatable {
  public var simulatorID: String
  public var display: String?

  public init(
    simulatorID: String,
    display: String? = nil
  ) {
    self.simulatorID = simulatorID
    self.display = display
  }
}

public struct LogRequest: Codable, Sendable, Equatable {
  public enum Level: String, Codable, Sendable, CaseIterable {
    case `default`
    case info
    case debug
  }

  public var simulatorID: String
  public var level: Level
  public var predicate: String?
  public var past: String?

  public init(
    simulatorID: String,
    level: Level = .default,
    predicate: String? = nil,
    past: String? = nil
  ) {
    self.simulatorID = simulatorID
    self.level = level
    self.predicate = predicate
    self.past = past
  }
}
