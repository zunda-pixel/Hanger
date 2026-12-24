import Darwin
import Foundation
public import HangerCore
import Network

public struct DaemonStartError: Error, CustomStringConvertible {
  public let description: String
}

public final class DaemonServer: Sendable {
  private let paths: HangerPaths
  private let manager: SessionManager
  private let simulators: SimulatorPool
  private let peers: PeerService
  private let workspaces: WorkspaceManager
  private let monitor = ResourceMonitor()
  private let jobs: JobQueue
  private let runner: CommandRunner

  public init(
    paths: HangerPaths,
    manager: SessionManager,
    simulators: SimulatorPool = SimulatorPool(),
    peers: PeerService? = nil,
    workspaces: WorkspaceManager? = nil,
    jobs: JobQueue? = nil,
    runner: CommandRunner = CommandRunner()
  ) {
    let jobMonitor = ResourceMonitor()
    self.jobs =
      jobs ?? JobQueue { try await jobMonitor.snapshot(sessions: [:], volume: paths.root) }
    self.runner = runner
    self.paths = paths
    self.manager = manager
    self.simulators = simulators
    self.peers = peers ?? PeerService(paths: paths)
    self.workspaces = workspaces ?? WorkspaceManager(paths: paths)
  }

  public func run(onReady: @escaping @Sendable () -> Void = {}) async throws {
    try preparePrivateDirectory()
    let lock = try acquireLock()
    defer { close(lock) }
    try await peers.open()
    try await workspaces.open()
    let socketPath = paths.socket.path(percentEncoded: false)
    unsafe unlink(socketPath)
    defer { unsafe unlink(socketPath) }

    await manager.setSessionEndHandler { [simulators] id in
      await simulators.holderEnded(.session(id))
    }

    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .unix(path: socketPath)
    let listener = try NWListener(using: parameters)
    let connections = AsyncThrowingStream<NWConnection, any Error> { continuation in
      listener.newConnectionHandler = { continuation.yield($0) }
      listener.stateUpdateHandler = { state in
        switch state {
        case .ready:
          unsafe chmod(socketPath, 0o600)
          onReady()
        case .waiting(let error), .failed(let error): continuation.finish(throwing: error)
        case .cancelled: continuation.finish()
        default: break
        }
      }
      continuation.onTermination = { _ in listener.cancel() }
      listener.start(queue: DispatchQueue(label: "hanger.listener"))
    }

    let result: Result<Void, any Error>
    do {
      try await withThrowingDiscardingTaskGroup { group in
        group.addTask {
          await self.peers.run { try await self.respond(toPeer: $0, on: $1) }
        }
        for try await connection in connections {
          group.addTask { await self.serve(FrameConnection(connection)) }
        }
        group.cancelAll()
      }
      result = .success(())
    } catch {
      result = .failure(error)
    }
    await Task {
      async let sessions: Void = manager.stopAll()
      async let devices: Void = simulators.shutDownAll()
      _ = await (sessions, devices)
    }.value
    try result.get()
  }

  private func preparePrivateDirectory() throws {
    let path = paths.root.path(percentEncoded: false)
    guard paths.isSocketPathUsable else {
      throw DaemonStartError(
        description: "\(path) is too long for a Unix socket. Set HANGER_HOME to a shorter path.")
    }
    try FileManager.default.createDirectory(
      at: paths.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var info = stat()
    guard unsafe stat(path, &info) == 0 else { throw POSIXFailure(operation: "stat \(path)", code: errno) }
    guard info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
      throw DaemonStartError(
        description: "\(path) must belong to you and be closed to others. Run: chmod 700 '\(path)'")
    }
  }

  private func acquireLock() throws -> Int32 {
    let path = paths.root.appending(path: "hangerd.lock").path(percentEncoded: false)
    let descriptor = unsafe open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw POSIXFailure(operation: "open \(path)", code: errno) }
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
      close(descriptor)
      throw DaemonStartError(description: "hangerd is already running.")
    }
    return descriptor
  }

  private func serve(_ connection: FrameConnection) async {
    defer { connection.cancel() }
    do {
      try await connection.start()
      let request = try await connection.receive(Request.self)
      try await handle(request, on: connection)
    } catch {
    }
  }

  private func respond(
    toPeer request: Request,
    on connection: FrameConnection
  ) async throws {
    switch request {
    case .createSession, .listSessions, .stopSession, .attach, .listCommits, .createWorkspace,
      .listWorkspaces, .removeWorkspace, .measureResources, .listSimulators, .run,
      .captureScreen, .readLog:
      try await handle(request, on: connection)
    default:
      try await connection.send(
        Response.failure(message: Response.unavailableToPeers))
    }
  }

  private func handle(
    _ request: Request,
    on connection: FrameConnection
  ) async throws {
    do {
      try await respond(to: request, on: connection)
    } catch {
      try await connection.send(Response.failure(message: "\(error)"))
    }
  }

  private func respond(
    to request: Request,
    on connection: FrameConnection
  ) async throws {
    switch request {
    case .status:
      let status = DaemonStatus(version: HangerVersion.current, processID: getpid())
      try await connection.send(Response.status(status))
    case .createSession(let request):
      let workspace = try await workspaces.availableWorkspace(containing: request.workingDirectory)
      let isWholeCopy = workspace?.path == request.workingDirectory
      let session = try await manager.create(
        request, name: isWholeCopy ? workspace?.repository.name : nil)
      try await connection.send(Response.session(session))
    case .listSessions:
      try await connection.send(Response.sessions(manager.sessions))
    case .listSessionsEverywhere:
      async let remote = peers.sessions()
      let local = HostSessions(host: nil, sessions: await manager.sessions)
      try await connection.send(Response.hostSessions([local] + remote))
    case .relay(let hostID, let request):
      try await peers.relay(request, from: connection, to: hostID)
    case .listPairedHosts:
      try await connection.send(Response.pairedHosts(peers.pairedHosts))
    case .stopSession(let id):
      try await connection.send(Response.session(manager.stop(id)))
    case .reportActivity(let id, let report):
      try await connection.send(Response.session(manager.record(report, for: id)))
    case .listSimulators:
      try await connection.send(Response.simulators(simulators.overview()))
    case .takeSimulator(let request):
      try await answer(connection) { [self] in .simulator(try await takeSimulator(request)) }
    case .releaseSimulator(let release):
      try await connection.send(Response.released(simulatorIDs: simulators.release(release)))
    case .captureScreen(let request):
      try await answer(connection) { [simulators, paths] in
        try FileManager.default.createDirectory(
          at: paths.uploads, withIntermediateDirectories: true)
        let file = paths.uploads.appending(path: "\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try await simulators.screenshot(request, to: file)
        try await file.forEachChunk { try await connection.send(.bytes($0)) }
        return .outputEnded
      }
    case .readLog(let request):
      try await answer(connection) { [simulators] in
        try await simulators.log(request) { try await connection.send(.bytes($0)) }
        return .outputEnded
      }
    case .startJob(let job):
      try await answer(connection) { [jobs] in
        try await jobs.start(job)
        return .jobStarted
      }
    case .listJobs:
      try await connection.send(Response.jobs(jobs.overview))
    case .listCommits(let repository):
      try await connection.send(Response.commits(workspaces.tips(of: repository)))
    case .createWorkspace(let request):
      try workspaces.validate(request)
      let bundle = try await workspaces.receiveUpload(from: connection)
      defer { try? FileManager.default.removeItem(at: bundle) }
      try await connection.send(Response.workspace(workspaces.create(request, from: bundle)))
    case .run(let request):
      try workspaces.validate(request.workspace)
      let bundle = try await workspaces.receiveUpload(from: connection)
      defer { try? FileManager.default.removeItem(at: bundle) }
      let workspace = try await workspaces.borrow(request.workspace, from: bundle)
      let result: Result<Void, any Error>
      do {
        try await whileConnected(connection) { [self] in
          try await run(request.command, in: workspace, on: connection)
        }
        result = .success(())
      } catch {
        result = .failure(error)
      }
      await workspaces.giveBack(workspace)
      try result.get()
    case .listWorkspaces:
      let directories = await activeDirectories()
      let statuses = await workspaces.statuses { directories.contains(where: $0.contains) }
      try await connection.send(Response.workspaces(statuses))
    case .removeWorkspace(let id, let force):
      let removed = try await workspaces.remove(id, force: force) {
        await self.activeDirectories().contains(where: $0.contains)
      }
      try await connection.send(Response.workspace(removed))
    case .measureResources:
      try await connection.send(Response.resources(resources()))
    case .measureResourcesEverywhere:
      async let remote = peers.resources()
      let local = HostResources(host: nil, resources: try await resources())
      try await connection.send(Response.hostResources([local] + remote))
    case .listHosts:
      try await connection.send(Response.hosts(peers.hosts()))
    case .listNearbyHosts:
      try await connection.send(Response.nearbyHosts(peers.nearbyHosts()))
    case .inviteHost:
      try await connection.send(Response.invitation(peers.invite()))
    case .pairHost(let target, let code):
      try await connection.send(Response.host(peers.pair(with: target, code: code)))
    case .removeHost(let id):
      try await connection.send(Response.host(peers.remove(id)))
    case .attach(let id, let size):
      let attachment = try await manager.attach(id, size: size)
      try? await relay(attachment, on: connection)
      await manager.detach(attachment)
    }
  }

  private func resources() async throws -> ResourceSnapshot {
    try await monitor.snapshot(sessions: manager.processIDs, volume: paths.root)
  }

  private func activeDirectories() async -> [String] {
    await manager.sessions.filter(\.state.isAlive).map(\.workingDirectory)
  }

  private func takeSimulator(_ request: SimulatorRequest) async throws -> SimulatorDevice {
    if case .session(let id) = request.holder, await !manager.isAlive(id) {
      throw SessionError.notFound(id)
    }
    return try await simulators.take(request)
  }

  private func run(
    _ command: [String],
    in workspace: Workspace,
    on connection: FrameConnection
  ) async throws {
    let output = paths.buildOutput(of: workspace)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    let command = PreparedCommand(command, in: workspace.directory, output: output)
    if let bundle = command.resultBundle,
      FileManager.default.fileExists(atPath: bundle.path(percentEncoded: false))
    {
      try FileManager.default.removeItem(at: bundle)
    }
    let send: @Sendable (RunData) async throws -> Void = {
      try await connection.send(.bytes($0.payload))
    }
    let code = try await runner.run(
      command, in: workspace.directory,
      waitForRoom: { [jobs] job in
        let notice = Task {
          try await Task.sleep(for: .seconds(1))
          try await connection.send(Response.jobWaiting)
        }
        defer { notice.cancel() }
        try await jobs.start(job)
        try await connection.send(Response.jobStarted)
      }, onData: send)
    try await runner.sendResultBundle(of: command, scratch: paths.uploads, onData: send)
    try await connection.send(Response.exited(code: code))
  }

  private func answer(
    _ connection: FrameConnection,
    with response: @escaping @Sendable () async throws -> Response
  ) async throws {
    try await whileConnected(connection) {
      let result: Response
      do {
        result = try await response()
      } catch {
        result = .failure(message: "\(error)")
      }
      try await connection.send(result)
    }
  }

  private func whileConnected(
    _ connection: FrameConnection,
    _ operation: @escaping @Sendable () async throws -> Void
  ) async throws {
    try await withThrowingTaskGroup { group in
      group.addTask { try await operation() }
      group.addTask {
        while try await connection.receive() != nil {}
        throw TransportError.closed
      }
      defer { group.cancelAll() }
      try await group.next()
    }
  }

  private func relay(
    _ attachment: SessionManager.Attachment,
    on connection: FrameConnection
  ) async throws {
    let id = attachment.session.id
    try await connection.send(Response.session(attachment.session))
    try await withThrowingTaskGroup(of: Bool.self) { group in
      group.addTask {
        do {
          for await _ in attachment.output.updates {
            while let output = attachment.output.next() {
              switch output {
              case .bytes(let data): try await connection.send(.bytes(data))
              case .exited(let code): try await connection.send(Response.exited(code: code))
              }
            }
          }
          return true
        } catch {
          return false
        }
      }
      group.addTask { [manager] in
        while let frame = try await connection.receive() {
          switch frame {
          case .bytes(let data):
            try await manager.write(data, to: id)
          case .message(let data):
            switch try JSONDecoder().decode(AttachControl.self, from: data) {
            case .resize(let size): await manager.resize(id, to: size)
            }
          }
        }
        return true
      }
      defer { group.cancelAll() }
      while let isDone = try await group.next(), !isDone {}
    }
  }
}
