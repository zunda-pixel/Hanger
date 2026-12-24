public import Foundation
public import HangerClient
import HangerCore
import HangerGit

public enum RunEvent: Sendable, Equatable {
  case copy(CopyEvent)
  case waiting
  case standardOutput(Data)
  case standardError(Data)
}

public struct RunError: Error, Equatable, CustomStringConvertible {
  public let description: String
}

extension DaemonClient {
  public func run(
    _ command: [String],
    inCopyOf directory: URL,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    onEvent: @escaping @Sendable (RunEvent) throws -> Void
  ) async throws -> Int32 {
    let destination = XcodeBuild.valueIndex(of: "-resultBundlePath", in: command).map {
      URL(filePath: command[$0], relativeTo: directory).standardizedFileURL
    }
    if let destination,
      FileManager.default.fileExists(atPath: destination.path(percentEncoded: false))
    {
      throw RunError(
        description: """
          \(destination.path(percentEncoded: false)) already exists. Remove it, or choose another \
          -resultBundlePath.
          """)
    }
    let archive = FileManager.default.temporaryDirectory.appending(
      path: "hanger-\(UUID().uuidString)")
    try Data().write(to: archive, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: archive) }
    let file = try FileHandle(forWritingTo: archive)
    defer { try? file.close() }

    let code = try await RepositorySnapshot.withSnapshot(
      of: directory, git: Git(directory: directory, environment: environment)
    ) { snapshot in
      let bundle = try await bundle(of: snapshot) { try onEvent(.copy($0)) }
      let request = RunRequest(
        workspace: WorkspaceRequest(
          repository: snapshot.repository, subdirectory: snapshot.subdirectory),
        command: RemotePath.relocate(
          command, from: snapshot.root, subdirectory: snapshot.subdirectory))
      return try await run(request, from: bundle) { event in
        switch event {
        case .waiting: try onEvent(.waiting)
        case .data(let output):
          switch output.kind {
          case .standardOutput: try onEvent(.standardOutput(output.data))
          case .standardError: try onEvent(.standardError(output.data))
          case .resultBundle: try file.write(contentsOf: output.data)
          }
        }
      }
    }
    if let destination, try file.offset() > 0 {
      try await DirectoryArchive.unpack(archive, to: destination)
    }
    return code
  }
}

enum RemotePath {
  static func relocate(
    _ command: [String],
    from root: URL,
    subdirectory: String
  ) -> [String] {
    let rootPath = root.resolvingSymlinksInPath().directoryPath
    let up = subdirectory.split(separator: "/").map { _ in "../" }.joined()
    return command.map { argument in
      guard argument.hasPrefix("/") else { return argument }
      let url = URL(filePath: argument).standardizedFileURL
      let paths = [url.directoryPath, url.resolvingSymlinksInPath().directoryPath]
      guard let path = paths.first(where: { $0 == rootPath || $0.hasPrefix(rootPath + "/") })
      else { return argument }
      return "./\(up)\(path.dropFirst(rootPath.count + 1))"
    }
  }
}
