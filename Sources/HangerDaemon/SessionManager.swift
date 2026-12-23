import Foundation
import HangerCore

struct SessionError: Error, CustomStringConvertible {
  let description: String

  static func notFound(_ id: UUID) -> Self { Self(description: "No session has the ID \(id).") }
  static func notADirectory(_ path: String) -> Self {
    Self(description: "\(path) is not a directory.")
  }
  static let shuttingDown = Self(description: "hangerd is shutting down.")
}

/// Starts agents and keeps them running whether or not anyone is attached.
public actor SessionManager {
  enum Output: Sendable, Equatable {
    case bytes(Data)
    case exited(code: Int32)
  }

  struct Attachment: Sendable {
    let id: UUID
    let session: Session
    let output: AsyncStream<Output>
  }

  private struct Entry {
    var session: Session
    let process: PTYProcess
    var scrollback = Scrollback()
    var subscribers: [UUID: AsyncStream<Output>.Continuation] = [:]
  }

  private static let maximumPendingChunks = 4096
  private static let exitedSessionLimit = 20

  private let environment: [String: String]
  private let stopGracePeriod: Duration
  private var entries: [UUID: Entry] = [:]
  private var isShuttingDown = false

  public init(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    stopGracePeriod: Duration = .seconds(5)
  ) {
    self.environment = environment
    self.stopGracePeriod = stopGracePeriod
  }

  public var sessions: [Session] {
    entries.values.map(\.session).sorted { $0.createdAt < $1.createdAt }
  }

  func create(_ request: SessionRequest) throws -> Session {
    guard !isShuttingDown else { throw SessionError.shuttingDown }
    var isDirectory: ObjCBool = false
    guard
      FileManager.default.fileExists(
        atPath: request.workingDirectory, isDirectory: &isDirectory), isDirectory.boolValue
    else { throw SessionError.notADirectory(request.workingDirectory) }

    let session = Session(agent: request.agent, workingDirectory: request.workingDirectory)
    let shell = LoginShell(environment: environment)
    let process = try PTYProcess(
      executable: shell.path,
      arguments: shell.arguments(for: request.agentCommand),
      environment: LoginShell.environment(from: environment, sessionID: session.id.uuidString),
      workingDirectory: request.workingDirectory,
      size: request.size)
    entries[session.id] = Entry(session: session, process: process)
    Task { await consume(process.events, for: session.id) }
    return session
  }

  /// Asks the agent to quit, and kills it if it is still there after the grace period.
  func stop(_ id: UUID) async throws -> Session {
    guard let entry = entries[id] else { throw SessionError.notFound(id) }
    guard entry.session.state.isAlive else { return entry.session }
    entry.process.signal(SIGHUP)
    let killer = Task { [stopGracePeriod] in
      try await Task.sleep(for: stopGracePeriod)
      entry.process.signal(SIGKILL)
    }
    defer { killer.cancel() }
    let attachment = try attach(id, size: nil)
    for await output in attachment.output {
      if case .exited = output { break }
    }
    return entries[id]?.session ?? entry.session
  }

  func stopAll() async {
    isShuttingDown = true
    await withTaskGroup { group in
      for session in sessions where session.state.isAlive {
        group.addTask { _ = try? await self.stop(session.id) }
      }
    }
  }

  /// Delivers earlier output first, then everything new, with nothing lost in between.
  func attach(_ id: UUID, size: TerminalSize?) throws -> Attachment {
    guard var entry = entries[id] else { throw SessionError.notFound(id) }
    let (output, continuation) = AsyncStream.makeStream(
      of: Output.self, bufferingPolicy: .bufferingOldest(Self.maximumPendingChunks))
    let replay = entry.scrollback.replay
    if !replay.isEmpty { continuation.yield(.bytes(replay)) }

    let attachmentID = UUID()
    if case .exited(let code) = entry.session.state {
      continuation.yield(.exited(code: code))
      continuation.finish()
    } else {
      entry.subscribers[attachmentID] = continuation
      entries[id] = entry
      if let size { entry.process.resize(size) }
    }
    return Attachment(id: attachmentID, session: entry.session, output: output)
  }

  func detach(_ attachment: Attachment) {
    entries[attachment.session.id]?.subscribers.removeValue(forKey: attachment.id)?.finish()
  }

  func write(_ data: Data, to id: UUID) {
    entries[id]?.process.write(data)
  }

  func resize(_ id: UUID, to size: TerminalSize) {
    entries[id]?.process.resize(size)
  }

  private func consume(_ events: AsyncStream<PTYProcess.Event>, for id: UUID) async {
    for await event in events {
      switch event {
      case .output(let data):
        entries[id]?.scrollback.append(data)
        broadcast(.bytes(data), to: id)
      case .exited(let code):
        entries[id]?.session.state = .exited(code: code)
        broadcast(.exited(code: code), to: id)
        entries[id]?.subscribers.values.forEach { $0.finish() }
        entries[id]?.subscribers = [:]
        forgetOldSessions()
      }
    }
  }

  private func broadcast(_ output: Output, to id: UUID) {
    guard let subscribers = entries[id]?.subscribers else { return }
    for (subscriber, continuation) in subscribers {
      if case .dropped = continuation.yield(output) {
        // Skipping output would garble the screen. A client this far behind has to attach again.
        continuation.finish()
        entries[id]?.subscribers[subscriber] = nil
      }
    }
  }

  private func forgetOldSessions() {
    let exited = sessions.filter { !$0.state.isAlive }
    for session in exited.dropLast(Self.exitedSessionLimit) { entries[session.id] = nil }
  }
}
