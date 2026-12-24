public import Foundation
public import HangerCore
import Network

public enum DaemonClientError: Error, Equatable, CustomStringConvertible {
  case notRunning
  case rejected(String)
  case lostCommand

  public var description: String {
    switch self {
    case .notRunning:
      "hangerd is not running. Start it with `hanger daemon install`, or run `hangerd` in a terminal."
    case .rejected(let message): message
    case .lostCommand:
      """
      The connection was lost, so how the command ended is unknown. Check that the Mac is awake and \
      running hangerd, then run it again.
      """
    }
  }
}

public struct DaemonClient: Sendable {
  private static let uploadChunkLength = 256 * 1024

  public let paths: HangerPaths
  public let hostID: String?

  public init(
    paths: HangerPaths = HangerPaths(),
    hostID: String? = nil
  ) {
    self.paths = paths
    self.hostID = hostID
  }

  public var isLocal: Bool { hostID == nil }

  public func on(_ hostID: String?) -> DaemonClient {
    DaemonClient(paths: paths, hostID: hostID)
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

  @discardableResult
  public func report(
    _ report: ActivityReport,
    for id: UUID
  ) async throws -> Session {
    try await session(from: .reportActivity(sessionID: id, report))
  }

  public func sessions() async throws -> [Session] {
    guard case .sessions(let sessions) = try await request(.listSessions) else {
      throw TransportError.unexpectedFrame
    }
    return sessions
  }

  public func sessionsEverywhere() async throws -> [HostSessions] {
    guard case .hostSessions(let hosts) = try await request(.listSessionsEverywhere) else {
      throw TransportError.unexpectedFrame
    }
    return hosts
  }

  public func simulators() async throws -> SimulatorOverview {
    guard case .simulators(let overview) = try await request(.listSimulators) else {
      throw TransportError.unexpectedFrame
    }
    return overview
  }

  public func takeSimulator(_ request: SimulatorRequest) async throws -> SimulatorDevice {
    guard case .simulator(let device) = try await self.request(.takeSimulator(request)) else {
      throw TransportError.unexpectedFrame
    }
    return device
  }

  public func screenshot(_ request: ScreenshotRequest) async throws -> Data {
    var image = Data()
    try await receiveOutput(of: .captureScreen(request)) { image.append($0) }
    return image
  }

  public func log(
    _ request: LogRequest,
    onData: (Data) throws -> Void
  ) async throws {
    try await receiveOutput(of: .readLog(request), onData: onData)
  }

  private func receiveOutput(
    of request: Request,
    onData: (Data) throws -> Void
  ) async throws {
    let connection = try await connect()
    defer { connection.cancel() }
    try await send(request, on: connection)
    while let frame = try await connection.receive() {
      switch frame {
      case .bytes(let data): try onData(data)
      case .message(let data):
        switch try JSONDecoder().decode(Response.self, from: data) {
        case .outputEnded: return
        case .failure(let message): throw DaemonClientError.rejected(message)
        default: throw TransportError.unexpectedFrame
        }
      }
    }
    throw TransportError.closed
  }

  public func releaseSimulator(_ release: SimulatorRelease) async throws -> [String] {
    guard case .released(let ids) = try await request(.releaseSimulator(release)) else {
      throw TransportError.unexpectedFrame
    }
    return ids
  }

  public func startJob(_ job: Job) async throws {
    guard case .jobStarted = try await request(.startJob(job)) else {
      throw TransportError.unexpectedFrame
    }
  }

  public func jobs() async throws -> JobOverview {
    guard case .jobs(let overview) = try await request(.listJobs) else {
      throw TransportError.unexpectedFrame
    }
    return overview
  }

  public func commits(of repository: Repository) async throws -> [String] {
    guard case .commits(let commits) = try await request(.listCommits(repository)) else {
      throw TransportError.unexpectedFrame
    }
    return commits
  }

  public func createWorkspace(
    _ request: WorkspaceRequest,
    from bundle: URL
  ) async throws -> Workspace {
    let response = try await send(.createWorkspace(request), uploading: bundle) { connection in
      try await Task { try await connection.receive(Response.self) }.value
    }
    return try workspace(from: response)
  }

  public func run(
    _ request: RunRequest,
    from bundle: URL,
    onEvent: @escaping @Sendable (RunUpdate) throws -> Void
  ) async throws -> Int32 {
    try await send(.run(request), uploading: bundle) { connection in
      var hasStarted = false
      while let frame = try await connection.receive() {
        switch frame {
        case .bytes(let payload): try onEvent(.data(RunData(payload: payload)))
        case .message(let data):
          switch try JSONDecoder().decode(Response.self, from: data) {
          case .jobWaiting: try onEvent(.waiting)
          case .jobStarted: hasStarted = true
          case .exited(let code): return code
          case .failure(let message): throw DaemonClientError.rejected(message)
          default: throw TransportError.unexpectedFrame
          }
        }
      }
      throw hasStarted ? DaemonClientError.lostCommand : TransportError.closed
    }
  }

  private func send<Value: Sendable>(
    _ request: Request,
    uploading bundle: URL,
    receive: @escaping @Sendable (FrameConnection) async throws -> Value
  ) async throws -> Value {
    let file = try FileHandle(forReadingFrom: bundle)
    defer { try? file.close() }
    let connection = try await connect()
    defer { connection.cancel() }
    try await send(request, on: connection)
    return try await withThrowingTaskGroup(of: Value?.self) { group in
      group.addTask { try await receive(connection) }
      group.addTask {
        do {
          try await withTaskCancellationHandler {
            while let data = try file.read(upToCount: Self.uploadChunkLength), !data.isEmpty {
              try await connection.send(.bytes(data))
            }
          } onCancel: {
            connection.cancel()
          }
          try Task.checkCancellation()
          try await connection.send(UploadControl.finished)
        } catch is NWError where !Task.isCancelled {
        } catch {
          connection.cancel()
          throw error
        }
        return nil
      }
      defer { group.cancelAll() }
      while let result = try await group.next() {
        if let result { return result }
      }
      throw TransportError.closed
    }
  }

  public func workspaces() async throws -> [WorkspaceStatus] {
    guard case .workspaces(let workspaces) = try await request(.listWorkspaces) else {
      throw TransportError.unexpectedFrame
    }
    return workspaces
  }

  public func removeWorkspace(
    _ id: String,
    force: Bool = false
  ) async throws -> Workspace {
    try workspace(from: try await request(.removeWorkspace(id: id, force: force)))
  }

  private func workspace(from response: Response) throws -> Workspace {
    switch response {
    case .workspace(let workspace): return workspace
    case .failure(let message): throw DaemonClientError.rejected(message)
    default: throw TransportError.unexpectedFrame
    }
  }

  public func resourcesEverywhere() async throws -> [HostResources] {
    guard case .hostResources(let hosts) = try await request(.measureResourcesEverywhere) else {
      throw TransportError.unexpectedFrame
    }
    return hosts
  }

  public func hosts() async throws -> [HostStatus] {
    guard case .hosts(let hosts) = try await request(.listHosts) else {
      throw TransportError.unexpectedFrame
    }
    return hosts
  }

  public func pairedHosts() async throws -> [PairedHost] {
    guard case .pairedHosts(let hosts) = try await request(.listPairedHosts) else {
      throw TransportError.unexpectedFrame
    }
    return hosts
  }

  public func nearbyHosts() async throws -> [NearbyHost] {
    guard case .nearbyHosts(let hosts) = try await request(.listNearbyHosts) else {
      throw TransportError.unexpectedFrame
    }
    return hosts
  }

  public func inviteHost() async throws -> Invitation {
    guard case .invitation(let invitation) = try await request(.inviteHost) else {
      throw TransportError.unexpectedFrame
    }
    return invitation
  }

  public func pairHost(
    _ target: PairingTarget,
    code: PairingCode
  ) async throws -> PairedHost {
    try await host(from: .pairHost(target, code: code))
  }

  public func removeHost(_ id: String) async throws -> PairedHost {
    try await host(from: .removeHost(id: id))
  }

  public func attach(
    to id: UUID,
    size: TerminalSize
  ) async throws -> AttachedSession {
    let connection = try await connect()
    guard
      case .session(let session) = try await exchange(.attach(id: id, size: size), on: connection)
    else { throw TransportError.unexpectedFrame }
    return AttachedSession(session: session, connection: connection)
  }

  private func host(from request: Request) async throws -> PairedHost {
    guard case .host(let host) = try await self.request(request) else {
      throw TransportError.unexpectedFrame
    }
    return host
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

  private func send(
    _ request: Request,
    on connection: FrameConnection
  ) async throws {
    try await connection.send(hostID.map { .relay(hostID: $0, request) } ?? request)
  }

  private func exchange(
    _ request: Request,
    on connection: FrameConnection
  ) async throws -> Response {
    try await send(request, on: connection)
    let response = try await connection.receive(Response.self)
    if case .failure(let message) = response { throw DaemonClientError.rejected(message) }
    return response
  }
}

public enum RunUpdate: Sendable, Equatable {
  case waiting
  case data(RunData)
}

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
