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
        guard !Task.isCancelled else { return attached.detach() }
        self?.onStatus(.attached)
        let code = await Self.relay(stream, to: attached) { self?.onOutput($0) }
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
  ) async -> Int32? {
    async let _: Void = send(commands, to: attached)
    defer { attached.detach() }
    while let event = try? await attached.nextEvent() {
      switch event {
      case .output(let data): onOutput(data)
      case .exited(let code): return code
      }
    }
    return nil
  }

  private nonisolated static func send(
    _ commands: AsyncStream<Command>,
    to attached: AttachedSession
  ) async {
    for await command in commands {
      switch command {
      case .input(let data): try? await attached.send(data)
      case .resize(let size): try? await attached.resize(size)
      }
    }
  }
}
