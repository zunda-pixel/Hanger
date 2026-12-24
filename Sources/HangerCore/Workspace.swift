public import Foundation

public struct Repository: Codable, Sendable, Equatable {
  public var name: String
  public var rootCommit: String
  public var originURL: String?

  public init(
    name: String,
    rootCommit: String,
    originURL: String? = nil
  ) {
    self.name = name
    self.rootCommit = rootCommit
    self.originURL = originURL
  }
}

public struct WorkspaceRequest: Codable, Sendable, Equatable {
  public var repository: Repository
  public var branch: String?
  public var subdirectory: String

  public init(
    repository: Repository,
    branch: String? = nil,
    subdirectory: String = ""
  ) {
    self.repository = repository
    self.branch = branch
    self.subdirectory = subdirectory
  }
}

public struct Workspace: Codable, Sendable, Equatable, Identifiable {
  public enum Purpose: String, Codable, Sendable {
    case builds
  }

  public let id: String
  public let repository: Repository
  public let branch: String
  public let path: String
  public let subdirectory: String
  public let createdAt: Date
  public let purpose: Purpose?

  public init(
    id: String,
    repository: Repository,
    branch: String,
    path: String,
    subdirectory: String = "",
    createdAt: Date = Date(),
    purpose: Purpose? = nil
  ) {
    self.id = id
    self.repository = repository
    self.branch = branch
    self.path = path
    self.subdirectory = subdirectory
    self.createdAt = createdAt
    self.purpose = purpose
  }

  public var directory: String { subdirectory.isEmpty ? path : "\(path)/\(subdirectory)" }

  public func contains(_ directory: String) -> Bool {
    let (directory, path) = (Self.canonical(directory), Self.canonical(path))
    return directory == path || directory.hasPrefix(path + "/")
  }

  private static func canonical(_ path: String) -> String {
    let resolved = URL(filePath: path).resolvingSymlinksInPath()
    let values = try? resolved.resourceValues(forKeys: [.canonicalPathKey])
    return values?.canonicalPath ?? resolved.path(percentEncoded: false)
  }
}

public struct WorkspaceStatus: Codable, Sendable, Equatable {
  public var workspace: Workspace
  public var isInUse: Bool
  public var byteCount: Int64

  public init(
    workspace: Workspace,
    isInUse: Bool,
    byteCount: Int64
  ) {
    self.workspace = workspace
    self.isInUse = isInUse
    self.byteCount = byteCount
  }
}

extension URL {
  public var directoryPath: String {
    let path = path(percentEncoded: false)
    return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
  }
}
