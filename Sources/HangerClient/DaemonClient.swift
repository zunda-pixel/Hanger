import HangerCore

/// Talks to the daemon on this Mac. Shared by the CLI, the MCP server and the app.
public struct DaemonClient: Sendable {
  public let paths: HangerPaths

  public init(paths: HangerPaths = HangerPaths()) {
    self.paths = paths
  }
}
