import Foundation
import HangerClient
import HangerCore

@MainActor
final class SessionConnection {
  enum Status: Equatable {
    case connecting
    case attached
    case exited(code: Int32)
    case disconnected(String)
  }

  private enum Command: Sendable {
    case input(Data)
    case resize(TerminalSize)
  }

  private let id: UUID
  private let client: DaemonClient
  private let onOutput: (Data) -> Void
  private let onStatus: (Status) -> Void
  private var commands: AsyncStream<Command>.Continuation?
  private var task: Task<Void, Never>?

  init(
    to id: UUID,
    client: DaemonClient,
    onOutput: @escaping (Data) -> Void,
    onStatus: @escaping (Status) -> Void
  ) {
    self.id = id
    self.client = client
    self.onOutput = onOutput
    self.onStatus = onStatus
  }

  isolated deinit { close() }

  func open(size: TerminalSize) {
    close()
    let (stream, continuation) = AsyncStream.makeStream(of: Command.self)
    commands = continuation
    onStatus(.connecting)
    task = Task { [weak self, id, client] in
      let status: Status
      do {
        let attached = try await client.attach(to: id, size: size)
        defer { attached.detach() }
        try Task.checkCancellation()
        self?.onStatus(.attached)
        let code = try await Self.relay(stream, to: attached) { self?.onOutput($0) }
        status = code.map(Status.exited) ?? .disconnected("The connection was lost.")
      } catch {
        status = .disconnected("\(error)")
      }
      if !Task.isCancelled { self?.finish(status) }
    }
  }

  func close() {
    task?.cancel()
    task = nil
    commands?.finish()
    commands = nil
  }

  func send(_ input: Data) { commands?.yield(.input(input)) }

  func resize(_ size: TerminalSize) { commands?.yield(.resize(size)) }

  private func finish(_ status: Status) {
    close()
    onStatus(status)
  }

  private static func relay(
    _ commands: AsyncStream<Command>,
    to attached: AttachedSession,
    onOutput: @escaping @MainActor (Data) -> Void
  ) async throws -> Int32? {
    try await withThrowingTaskGroup(of: Int32?.self) { group in
      group.addTask {
        for await command in commands {
          switch command {
          case .input(let data): try await attached.send(data)
          case .resize(let size): try await attached.resize(size)
          }
        }
        return nil
      }
      group.addTask {
        while let event = try await attached.nextEvent() {
          switch event {
          case .output(let data): await onOutput(data)
          case .exited(let code): return code
          }
        }
        return nil
      }
      defer { group.cancelAll() }
      return try await group.next() ?? nil
    }
  }
}
