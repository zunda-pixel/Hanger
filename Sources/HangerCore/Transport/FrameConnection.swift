import Foundation
import Network
import Synchronization

/// Sends and receives ``Frame`` values over a Network framework connection.
public final class FrameConnection: Sendable {
  private let connection: NWConnection

  public init(_ connection: NWConnection) {
    self.connection = connection
  }

  /// Waits until the connection is usable. An unreachable endpoint throws instead of being retried.
  public func start() async throws {
    let resumed = Mutex(false)
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        @Sendable func finish(_ result: Result<Void, any Error>) {
          let isFirst = resumed.withLock { done in
            defer { done = true }
            return !done
          }
          if isFirst { continuation.resume(with: result) }
        }
        connection.stateUpdateHandler = { state in
          switch state {
          case .ready: finish(.success(()))
          case .waiting(let error), .failed(let error): finish(.failure(error))
          case .cancelled: finish(.failure(TransportError.closed))
          default: break
          }
        }
        connection.start(queue: DispatchQueue(label: "hanger.connection"))
      }
    } onCancel: {
      connection.cancel()
    }
  }

  public func send(_ frame: Frame) async throws {
    let data = try frame.encoded()
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
      connection.send(
        content: data,
        completion: .contentProcessed { error in
          if let error { continuation.resume(throwing: error) } else { continuation.resume() }
        })
    }
  }

  public func send(_ message: some Encodable) async throws {
    try await send(.message(JSONEncoder().encode(message)))
  }

  /// Returns `nil` once the other side has closed the connection.
  public func receive() async throws -> Frame? {
    guard let header = try await read(count: Frame.headerLength) else { return nil }
    let parsed = try Frame.Header(header)
    guard parsed.length > 0 else { return parsed.frame(payload: Data()) }
    guard let payload = try await read(count: parsed.length) else { throw TransportError.closed }
    return parsed.frame(payload: payload)
  }

  public func receive<Message: Decodable>(_ type: Message.Type) async throws -> Message {
    switch try await receive() {
    case .message(let data): return try JSONDecoder().decode(type, from: data)
    case .bytes: throw TransportError.unexpectedFrame
    case nil: throw TransportError.closed
    }
  }

  public func cancel() {
    connection.cancel()
  }

  private func read(count: Int) async throws -> Data? {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        connection.receive(minimumIncompleteLength: count, maximumLength: count) {
          data, _, _, error in
          if let data, data.count == count {
            continuation.resume(returning: data)
          } else if let data, !data.isEmpty {
            continuation.resume(throwing: TransportError.closed)
          } else if let error {
            continuation.resume(throwing: error)
          } else {
            continuation.resume(returning: nil)
          }
        }
      }
    } onCancel: {
      connection.cancel()
    }
  }
}
