public import Foundation

public struct Job: Codable, Sendable, Equatable {
  public static let environmentVariable = "HANGER_JOB"

  public var processID: Int32
  public var tool: String
  public var directory: String
  public var derivedData: String?
  public var sessionID: UUID?

  public init(
    processID: Int32,
    tool: String,
    directory: String,
    derivedData: String? = nil,
    sessionID: UUID? = nil
  ) {
    self.processID = processID
    self.tool = tool
    self.directory = directory
    self.derivedData = derivedData
    self.sessionID = sessionID
  }
}

public struct JobOverview: Codable, Sendable, Equatable {
  public var running: [Job]
  public var waiting: [Job]

  public init(
    running: [Job],
    waiting: [Job]
  ) {
    self.running = running
    self.waiting = waiting
  }
}
