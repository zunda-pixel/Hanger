import Foundation
import HangerCore
import Network

public enum DaemonClientError: Error, Equatable, CustomStringConvertible {
  case notRunning
  case rejected(String)

  public var description: String {
    switch self {
    case .notRunning:
      "hangerd is not running. Start it with `hanger daemon install`, or run `hangerd` in a terminal."
    case .rejected(let message): message
    }
  }
}

/// Talks to the daemon on this Mac. Shared by the CLI, the MCP server and the app.
public struct DaemonClient: Sendable {
  public let paths: HangerPaths

  public init(paths: HangerPaths = HangerPaths()) {
    self.paths = paths
  }

  public func status() async throws -> DaemonStatus {
    guard case .status(let status) = try await request(.status) else {
      throw TransportError.unexpectedFrame
    }
    return status
  }

  public func createSession(_ request: SessionRequest) async throws -> Session {
    try await session(from: .createSession(request))
  }

  public func stopSession(_ id: UUID) async throws -> Session {
    try await session(from: .stopSession(id: id))
  }

  public func sessions() async throws -> [Session] {
    guard case .sessions(let sessions) = try await request(.listSessions) else {
      throw TransportError.unexpectedFrame
    }
    return sessions
  }

  public func attach(to id: UUID, size: TerminalSize) async throws -> AttachedSession {
    let connection = try await connect()
    guard
      case .session(let session) = try await exchange(.attach(id: id, size: size), on: connection)
    else { throw TransportError.unexpectedFrame }
    return AttachedSession(session: session, connection: connection)
  }

  private func session(from request: Request) async throws -> Session {
    guard case .session(let session) = try await self.request(request) else {
      throw TransportError.unexpectedFrame
    }
    return session
  }

  private func request(_ request: Request) async throws -> Response {
    let connection = try await connect()
    defer { connection.cancel() }
    return try await exchange(request, on: connection)
  }

  private func connect() async throws -> FrameConnection {
    let path = paths.socket.path(percentEncoded: false)
    let connection = FrameConnection(NWConnection(to: .unix(path: path), using: .tcp))
    do {
      try await connection.start()
    } catch NWError.posix(let code) where code == .ENOENT || code == .ECONNREFUSED {
      connection.cancel()
      throw DaemonClientError.notRunning
    }
    return connection
  }

  private func exchange(_ request: Request, on connection: FrameConnection) async throws -> Response {
    try await connection.send(request)
    let response = try await connection.receive(Response.self)
    if case .failure(let message) = response { throw DaemonClientError.rejected(message) }
    return response
  }
}

/// A live view of one session. Closing it leaves the session running.
public struct AttachedSession: Sendable {
  public enum Event: Sendable, Equatable {
    case output(Data)
    case exited(code: Int32)
  }

  public let session: Session
  let connection: FrameConnection

  public func send(_ input: Data) async throws {
    try await connection.send(.bytes(input))
  }

  public func resize(_ size: TerminalSize) async throws {
    try await connection.send(AttachControl.resize(size))
  }

  /// Returns `nil` if the daemon closed the connection before the session ended.
  public func nextEvent() async throws -> Event? {
    switch try await connection.receive() {
    case .bytes(let data):
      return .output(data)
    case .message(let data):
      guard case .exited(let code) = try JSONDecoder().decode(Response.self, from: data) else {
        throw TransportError.unexpectedFrame
      }
      return .exited(code: code)
    case nil:
      return nil
    }
  }

  public func detach() {
    connection.cancel()
  }
}
