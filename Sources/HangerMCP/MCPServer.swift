public import HangerClient

public struct MCPServer: Sendable {
  public let client: DaemonClient

  public init(client: DaemonClient) {
    self.client = client
  }
}
