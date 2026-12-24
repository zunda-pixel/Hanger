public import Foundation
public import HangerClient
public import HangerCore
import HangerGit

public enum CopyEvent: Sendable, Equatable {
  case leavingOut(paths: [String])
  case sending(repository: String, byteCount: Int64)
}

extension DaemonClient {
  public func startSession(
    _ request: SessionRequest,
    accept: @Sendable () async -> Bool = { !Task.isCancelled }
  ) async throws -> Session {
    try Task.checkCancellation()
    let session = try await Task { try await createSession(request) }.value
    if await accept() { return session }
    _ = try? await Task { try await stopSession(session.id) }.value
    throw CancellationError()
  }

  public func startSession(
    _ request: SessionRequest,
    inCopyOf directory: URL,
    branch: String?,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    accept: @Sendable () async -> Bool = { !Task.isCancelled },
    onEvent: @escaping @Sendable (CopyEvent) -> Void
  ) async throws -> Session {
    let copy = try await sendCopy(
      of: directory, branch: branch, environment: environment, onEvent: onEvent)
    do {
      var request = request
      request.workingDirectory = copy.directory
      return try await startSession(request, accept: accept)
    } catch {
      _ = try? await Task { try await removeWorkspace(copy.id) }.value
      throw error
    }
  }

  private func sendCopy(
    of directory: URL,
    branch: String?,
    environment: [String: String],
    onEvent: @Sendable (CopyEvent) -> Void
  ) async throws -> Workspace {
    try await RepositorySnapshot.withSnapshot(
      of: directory, git: Git(directory: directory, environment: environment)
    ) { snapshot in
      if !snapshot.missingPaths.isEmpty { onEvent(.leavingOut(paths: snapshot.missingPaths)) }
      let commits = try await commits(of: snapshot.repository)
      let bundle = try await snapshot.bundle(excluding: commits)
      let size = Int64(try bundle.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
      onEvent(.sending(repository: snapshot.repository.name, byteCount: size))
      return try await createWorkspace(
        WorkspaceRequest(
          repository: snapshot.repository, branch: branch, subdirectory: snapshot.subdirectory),
        from: bundle)
    }
  }
}
