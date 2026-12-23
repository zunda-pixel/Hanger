import HangerClient

/// The stdio MCP server that agents use to borrow simulators.
public struct MCPServer: Sendable {
  public let client: DaemonClient

  public init(client: DaemonClient) {
    self.client = client
  }
}
