public import Foundation

public struct HangerPaths: Sendable, Equatable {
  public static let homeVariable = "HANGER_HOME"

  public static let maximumSocketPathLength = 103

  public let root: URL

  public init(root: URL) {
    self.root = root
  }

  public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
    if let home = environment[Self.homeVariable], !home.isEmpty {
      root = URL(filePath: home, directoryHint: .isDirectory)
    } else {
      root = URL.applicationSupportDirectory.appending(
        path: "Hanger", directoryHint: .isDirectory)
    }
  }

  public var socket: URL { root.appending(path: "hangerd.sock") }
  public var identity: URL { root.appending(path: "identity.json") }
  public var hosts: URL { root.appending(path: "hosts.json") }
  public var logs: URL { root.appending(path: "logs", directoryHint: .isDirectory) }

  public var isSocketPathUsable: Bool {
    socket.path(percentEncoded: false).utf8.count <= Self.maximumSocketPathLength
  }
}
