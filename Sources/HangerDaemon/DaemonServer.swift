import Darwin
import Foundation
import HangerCore
import Network

public struct DaemonStartError: Error, CustomStringConvertible {
  public let description: String
}

/// Serves the clients on this Mac over a Unix socket.
///
/// Whoever can connect can run commands as this user, so the socket lives in a private directory.
public final class DaemonServer: Sendable {
  private let paths: HangerPaths
  private let manager: SessionManager

  public init(paths: HangerPaths, manager: SessionManager) {
    self.paths = paths
    self.manager = manager
  }

  /// Runs until the surrounding task is cancelled, then stops every session.
  public func run(onReady: @escaping @Sendable () -> Void = {}) async throws {
    try preparePrivateDirectory()
    let lock = try acquireLock()
    defer { close(lock) }
    // Holding the lock means no daemon is behind this socket. It was left by one that crashed.
    let socketPath = paths.socket.path(percentEncoded: false)
    unlink(socketPath)
    defer { unlink(socketPath) }

    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .unix(path: socketPath)
    let listener = try NWListener(using: parameters)
    let connections = AsyncThrowingStream<NWConnection, any Error> { continuation in
      listener.newConnectionHandler = { continuation.yield($0) }
      listener.stateUpdateHandler = { state in
        switch state {
        case .ready:
          chmod(socketPath, 0o600)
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
        for try await connection in connections {
          group.addTask { await self.serve(FrameConnection(connection)) }
        }
        group.cancelAll()
      }
      result = .success(())
    } catch {
      result = .failure(error)
    }
    await manager.stopAll()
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
    guard stat(path, &info) == 0 else { throw POSIXFailure(operation: "stat \(path)", code: errno) }
    guard info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
      throw DaemonStartError(
        description: "\(path) must belong to you and be closed to others. Run: chmod 700 '\(path)'")
    }
  }

  private func acquireLock() throws -> Int32 {
    let path = paths.root.appending(path: "hangerd.lock").path(percentEncoded: false)
    let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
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
      do {
        try await respond(to: request, on: connection)
      } catch {
        try await connection.send(Response.failure(message: "\(error)"))
      }
    } catch {
      // The client went away. There is nobody left to tell.
    }
  }

  private func respond(to request: Request, on connection: FrameConnection) async throws {
    switch request {
    case .status:
      let status = DaemonStatus(version: HangerVersion.current, processID: getpid())
      try await connection.send(Response.status(status))
    case .createSession(let request):
      try await connection.send(Response.session(manager.create(request)))
    case .listSessions:
      try await connection.send(Response.sessions(manager.sessions))
    case .stopSession(let id):
      try await connection.send(Response.session(manager.stop(id)))
    case .attach(let id, let size):
      let attachment = try await manager.attach(id, size: size)
      try? await relay(attachment, on: connection)
      await manager.detach(attachment)
    }
  }

  private func relay(
    _ attachment: SessionManager.Attachment, on connection: FrameConnection
  ) async throws {
    let id = attachment.session.id
    try await connection.send(Response.session(attachment.session))
    try await withThrowingTaskGroup { group in
      group.addTask {
        for await output in attachment.output {
          switch output {
          case .bytes(let data): try await connection.send(.bytes(data))
          case .exited(let code): try await connection.send(Response.exited(code: code))
          }
        }
      }
      group.addTask { [manager] in
        while let frame = try await connection.receive() {
          switch frame {
          case .bytes(let data):
            await manager.write(data, to: id)
          case .message(let data):
            switch try JSONDecoder().decode(AttachControl.self, from: data) {
            case .resize(let size): await manager.resize(id, to: size)
            }
          }
        }
      }
      // Either the session ended or the client left. The other half has nothing more to do.
      defer { group.cancelAll() }
      try await group.next()
    }
  }
}
