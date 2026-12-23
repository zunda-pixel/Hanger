import HangerCore

/// Owns this Mac's sessions, simulators and build slots.
public actor Daemon {
  public let paths: HangerPaths

  public init(paths: HangerPaths) {
    self.paths = paths
  }
}
