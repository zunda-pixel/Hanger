public import Foundation
public import HangerCore

struct SessionError: Error, CustomStringConvertible {
  let description: String

  static func notFound(_ id: UUID) -> Self { Self(description: "No session has the ID \(id).") }
  static func notADirectory(_ path: String) -> Self {
    Self(description: "\(path) is not a directory.")
  }
  static let shuttingDown = Self(description: "hangerd is shutting down.")
}

public actor SessionManager {
  struct Attachment: Sendable {
    let id: UUID
    let session: Session
    let output: OutputBuffer
  }

  private struct Entry {
    var session: Session
    let process: PTYProcess
    var scrollback = Scrollback()
    var subscribers: [UUID: OutputBuffer] = [:]
    var waitingAgents: Set<String?> = []
    var exitWaiters: [CheckedContinuation<Void, Never>] = []
  }

  private static let exitedSessionLimit = 20

  private let environment: [String: String]
  private let stopGracePeriod: Duration
  private let shims: SessionShims?
  private var entries: [UUID: Entry] = [:]
  private var isShuttingDown = false
  private var onSessionEnd: @Sendable (UUID) async -> Void = { _ in }

  public init(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    stopGracePeriod: Duration = .seconds(5),
    shims: SessionShims? = nil
  ) {
    self.environment = environment
    self.stopGracePeriod = stopGracePeriod
    self.shims = shims
  }

  public var sessions: [Session] {
    entries.values.map(\.session).sorted { $0.createdAt < $1.createdAt }
  }

  func setSessionEndHandler(_ handler: @escaping @Sendable (UUID) async -> Void) {
    onSessionEnd = handler
  }

  var processIDs: [UUID: pid_t] {
    entries.filter { $0.value.session.state.isAlive }.mapValues(\.process.processID)
  }

  func isAlive(_ id: UUID) -> Bool {
    entries[id]?.session.state.isAlive ?? false
  }

  func create(
    _ request: SessionRequest,
    repositoryName: String? = nil
  ) throws -> Session {
    guard !isShuttingDown else { throw SessionError.shuttingDown }
    var isDirectory: ObjCBool = false
    guard
      unsafe FileManager.default.fileExists(
        atPath: request.workingDirectory, isDirectory: &isDirectory), isDirectory.boolValue
    else { throw SessionError.notADirectory(request.workingDirectory) }

    try shims?.install()

    let session = Session(
      agent: request.agent, workingDirectory: request.workingDirectory,
      repositoryName: repositoryName)
    let shell = LoginShell(environment: environment)
    let base = LoginShell.environment(from: environment, sessionID: session.id.uuidString)
    let command = try request.agentCommand(
      connection: shims?.connection(sessionID: session.id.uuidString))
    let process = try PTYProcess(
      executable: shell.path,
      arguments: shell.arguments(for: command),
      environment: shims?.environment(from: base) ?? base,
      workingDirectory: request.workingDirectory,
      size: request.size)
    entries[session.id] = Entry(session: session, process: process)
    Task { await consume(process.events, for: session.id) }
    return session
  }

  func record(
    _ report: ActivityReport,
    for id: UUID
  ) throws -> Session {
    guard var entry = entries[id] else { throw SessionError.notFound(id) }
    guard entry.session.state.isAlive else { return entry.session }
    switch report.activity {
    case .prompted: entry.waitingAgents = []
    case .running: entry.waitingAgents.remove(report.subagentID)
    case .waiting: entry.waitingAgents.insert(report.subagentID)
    }
    entry.session.state = entry.waitingAgents.isEmpty ? .running : .waitingForInput
    entries[id] = entry
    return entry.session
  }

  func stop(_ id: UUID) async throws -> Session {
    guard let entry = entries[id] else { throw SessionError.notFound(id) }
    guard entry.session.state.isAlive else { return entry.session }
    entry.process.signal(SIGHUP)
    let killer = Task { [stopGracePeriod] in
      try await Task.sleep(for: stopGracePeriod)
      entry.process.signal(SIGKILL)
    }
    defer { killer.cancel() }
    await withCheckedContinuation { entries[id]?.exitWaiters.append($0) }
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

  func attach(
    _ id: UUID,
    size: TerminalSize
  ) throws -> Attachment {
    guard var entry = entries[id] else { throw SessionError.notFound(id) }
    let output = OutputBuffer()
    _ = output.append(entry.scrollback.replay)

    let attachmentID = UUID()
    if case .exited(let code) = entry.session.state {
      output.finish(exitCode: code)
    } else {
      entry.subscribers[attachmentID] = output
      entries[id] = entry
      entry.process.resize(size)
    }
    return Attachment(id: attachmentID, session: entry.session, output: output)
  }

  func detach(_ attachment: Attachment) {
    entries[attachment.session.id]?.subscribers.removeValue(forKey: attachment.id)?.finish()
  }

  func write(
    _ data: Data,
    to id: UUID
  ) async throws {
    guard let process = entries[id]?.process else { return }
    process.write(data)
    try await process.waitUntilWritable()
  }

  func resize(
    _ id: UUID,
    to size: TerminalSize
  ) {
    entries[id]?.process.resize(size)
  }

  private func consume(
    _ events: AsyncStream<PTYProcess.Event>,
    for id: UUID
  ) async {
    for await event in events {
      switch event {
      case .output(let data):
        entries[id]?.scrollback.append(data)
        broadcast(data, to: id)
      case .exited(let code):
        entries[id]?.session.state = .exited(code: code)
        entries[id]?.subscribers.values.forEach { $0.finish(exitCode: code) }
        entries[id]?.subscribers = [:]
        entries[id]?.exitWaiters.forEach { $0.resume() }
        entries[id]?.exitWaiters = []
        forgetOldSessions()
        await onSessionEnd(id)
      }
    }
  }

  private func broadcast(
    _ data: Data,
    to id: UUID
  ) {
    guard let entry = entries[id] else { return }
    for subscriber in entry.subscribers.values where !subscriber.append(data) {
      subscriber.restart(with: entry.scrollback.replay)
    }
  }

  private func forgetOldSessions() {
    let exited = sessions.filter { !$0.state.isAlive }
    for session in exited.dropLast(Self.exitedSessionLimit) { entries[session.id] = nil }
  }
}
