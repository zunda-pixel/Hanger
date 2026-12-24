import ArgumentParser
import Darwin
import Foundation
import HangerClient
import HangerCore
import HangerMCP

struct MCPCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "mcp",
    abstract: "Serve Hanger's tools to an agent over MCP.",
    discussion: "Sessions that Hanger starts are already connected to it.")

  func run() async throws {
    let environment = ProcessInfo.processInfo.environment
    let holder =
      environment["HANGER_SESSION_ID"].flatMap(UUID.init).map(SimulatorHolder.session)
      ?? .process(getpid())
    try await MCPServer(client: DaemonClient(), holder: holder).run()
  }
}
