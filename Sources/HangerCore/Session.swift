public import Foundation

public enum AgentKind: String, Codable, Sendable, CaseIterable {
  case claude
  case codex
}

public enum AgentActivity: String, Codable, Sendable, CaseIterable {
  case running
  case waiting
}

public enum SessionState: Codable, Sendable, Equatable {
  case running
  case waitingForInput
  case exited(code: Int32)

  public var isAlive: Bool {
    if case .exited = self { false } else { true }
  }
}

public struct Session: Codable, Sendable, Identifiable, Equatable {
  public let id: UUID
  public let agent: AgentKind
  public let workingDirectory: String
  public let createdAt: Date
  public var state: SessionState

  public init(
    id: UUID = UUID(),
    agent: AgentKind,
    workingDirectory: String,
    createdAt: Date = Date(),
    state: SessionState = .running
  ) {
    self.id = id
    self.agent = agent
    self.workingDirectory = workingDirectory
    self.createdAt = createdAt
    self.state = state
  }
}
