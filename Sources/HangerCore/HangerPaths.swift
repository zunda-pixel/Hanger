public import Foundation

public struct HangerPaths: Sendable, Equatable {
  public static let homeVariable = "HANGER_HOME"

  public static let maximumSocketPathLength = 103

  public let root: URL
  public let workspaces: URL

  public init(root: URL) {
    self.init(
      root: root,
      workspaces: root.appending(path: "workspaces", directoryHint: .isDirectory))
  }

  private init(
    root: URL,
    workspaces: URL
  ) {
    self.root = root
    self.workspaces = workspaces
  }

  public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
    if let home = environment[Self.homeVariable], !home.isEmpty {
      self.init(root: URL(filePath: home, directoryHint: .isDirectory))
    } else {
      self.init(
        root: URL.applicationSupportDirectory.appending(
          path: "Hanger", directoryHint: .isDirectory),
        workspaces: URL.homeDirectory.appending(
          path: "Hanger/workspaces", directoryHint: .isDirectory))
    }
  }

  public var socket: URL { root.appending(path: "hangerd.sock") }
  public var identity: URL { root.appending(path: "identity.json") }
  public var hosts: URL { root.appending(path: "hosts.json") }
  public var workspaceRecords: URL { root.appending(path: "workspaces.json") }
  public var repositories: URL {
    root.appending(path: "repositories", directoryHint: .isDirectory)
  }
  public var uploads: URL { root.appending(path: "uploads", directoryHint: .isDirectory) }
  public var logs: URL { root.appending(path: "logs", directoryHint: .isDirectory) }

  public var isSocketPathUsable: Bool {
    socket.path(percentEncoded: false).utf8.count <= Self.maximumSocketPathLength
  }
}
