import Foundation

/// Locations of everything Hanger keeps on disk.
///
/// `HANGER_HOME` overrides the root, so several daemons can run side by side on one Mac.
public struct HangerPaths: Sendable, Equatable {
  public static let homeVariable = "HANGER_HOME"

  /// `sockaddr_un.sun_path` holds 104 bytes on macOS, including the terminating NUL.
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
  public var logs: URL { root.appending(path: "logs", directoryHint: .isDirectory) }

  public var isSocketPathUsable: Bool {
    socket.path(percentEncoded: false).utf8.count <= Self.maximumSocketPathLength
  }
}
