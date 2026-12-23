import Foundation

public struct TerminalSize: Codable, Sendable, Equatable {
  public var columns: UInt16
  public var rows: UInt16

  public init(columns: UInt16, rows: UInt16) {
    self.columns = columns
    self.rows = rows
  }

  public static let standard = TerminalSize(columns: 80, rows: 24)
}

/// Which earlier conversation an agent should pick up.
public enum Resume: Codable, Sendable, Equatable {
  case latest
  case conversation(String)
}

public struct SessionRequest: Codable, Sendable, Equatable {
  public var agent: AgentKind
  public var workingDirectory: String
  public var resume: Resume?
  /// Extra arguments passed to the agent as they are.
  public var arguments: [String]
  /// Replaces the agent's usual command name, for an agent that is not on `PATH`.
  public var executable: String?
  public var size: TerminalSize

  public init(
    agent: AgentKind,
    workingDirectory: String,
    resume: Resume? = nil,
    arguments: [String] = [],
    executable: String? = nil,
    size: TerminalSize = .standard
  ) {
    self.agent = agent
    self.workingDirectory = workingDirectory
    self.resume = resume
    self.arguments = arguments
    self.executable = executable
    self.size = size
  }
}

public struct DaemonStatus: Codable, Sendable, Equatable {
  public let version: String
  public let processID: Int32

  public init(version: String, processID: Int32) {
    self.version = version
    self.processID = processID
  }
}

/// The first message on a connection.
///
/// After `attach`, the connection carries terminal bytes both ways, plus ``AttachControl`` messages
/// from the client and a final ``Response/exited(code:)`` from the daemon.
public enum Request: Codable, Sendable, Equatable {
  case status
  case createSession(SessionRequest)
  case listSessions
  case stopSession(id: UUID)
  case attach(id: UUID, size: TerminalSize)
}

public enum AttachControl: Codable, Sendable, Equatable {
  case resize(TerminalSize)
}

public enum Response: Codable, Sendable, Equatable {
  case status(DaemonStatus)
  case session(Session)
  case sessions([Session])
  case exited(code: Int32)
  case failure(message: String)
}
