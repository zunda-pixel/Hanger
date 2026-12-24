public import HangerCore

public struct DaemonClient: Sendable {
  public let paths: HangerPaths

  public init(paths: HangerPaths = HangerPaths()) {
    self.paths = paths
  }
}
