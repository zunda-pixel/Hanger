public import Foundation

public struct RunRequest: Codable, Sendable, Equatable {
  public var workspace: WorkspaceRequest
  public var command: [String]

  public init(
    workspace: WorkspaceRequest,
    command: [String]
  ) {
    self.workspace = workspace
    self.command = command
  }
}

public struct RunData: Sendable, Equatable {
  public enum Kind: UInt8, Sendable {
    case standardOutput = 1
    case standardError
    case resultBundle
  }

  public let kind: Kind
  public let data: Data

  public init(
    _ kind: Kind,
    _ data: Data
  ) {
    self.kind = kind
    self.data = data
  }

  public init(payload: Data) throws {
    guard let kind = payload.first.flatMap(Kind.init) else { throw TransportError.unexpectedFrame }
    self.init(kind, payload.dropFirst())
  }

  public var payload: Data { Data([kind.rawValue]) + data }
}
