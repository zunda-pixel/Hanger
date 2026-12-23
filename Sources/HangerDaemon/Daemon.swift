public import HangerCore

public actor Daemon {
  public let paths: HangerPaths

  public init(paths: HangerPaths) {
    self.paths = paths
  }
}
