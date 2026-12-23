import Foundation
import Synchronization

final class OutputBuffer: Sendable {
  enum Output: Sendable, Equatable {
    case bytes(Data)
    case exited(code: Int32)
  }

  private struct State {
    var pending = Data()
    var exitCode: Int32?
  }

  static let chunkSize = 256 * 1024

  let updates: AsyncStream<Void>
  private let continuation: AsyncStream<Void>.Continuation
  private let limit: Int
  private let state = Mutex(State())

  init(limit: Int = 4 * 1024 * 1024) {
    self.limit = limit
    (updates, continuation) = AsyncStream.makeStream(
      of: Void.self, bufferingPolicy: .bufferingNewest(1))
  }

  func append(_ data: Data) -> Bool {
    let fits = state.withLock { state in
      guard state.pending.count + data.count <= limit else { return false }
      state.pending.append(data)
      return true
    }
    if fits { continuation.yield() }
    return fits
  }

  func restart(with replay: Data) {
    state.withLock { $0.pending = Data("\u{18}\u{1B}c".utf8) + replay }
    continuation.yield()
  }

  func finish(exitCode: Int32? = nil) {
    state.withLock { $0.exitCode = exitCode }
    continuation.yield()
    continuation.finish()
  }

  func next() -> Output? {
    state.withLock { state in
      guard state.pending.isEmpty else {
        let chunk = Data(state.pending.prefix(Self.chunkSize))
        state.pending = Data(state.pending.dropFirst(Self.chunkSize))
        return .bytes(chunk)
      }
      defer { state.exitCode = nil }
      return state.exitCode.map { .exited(code: $0) }
    }
  }
}
