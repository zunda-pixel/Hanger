import Foundation
public import HangerClient
public import HangerCore
public import MCP

public struct MCPServer: Sendable {
  public let client: DaemonClient
  public let holder: SimulatorHolder

  public init(
    client: DaemonClient,
    holder: SimulatorHolder
  ) {
    self.client = client
    self.holder = holder
  }

  public func run(on transport: any Transport = StdioTransport()) async throws {
    let server = Server(
      name: "hanger",
      version: HangerVersion.current,
      instructions: """
        iOS simulators on this Mac are shared by several agents. Before you boot, install on or \
        test with a simulator, borrow one with sim_lease and use the UDID it returns, with every \
        tool, Xcode included. Never create, clone or delete simulators. Return it with \
        sim_release when you no longer need it, so that others can use it.
        """)
    await addTools(to: server)
    try await server.start(transport: transport)
    try await server.waitUntilFinished()
  }

  private func addTools(to server: Server) async {
    await server.addTool(
      Tool(
        name: "sim_lease",
        description: """
          Borrow an existing iOS simulator and boot it. Waits, possibly for a long time, while all \
          matching ones are in use. Returns its UDID. You can hold one at a time.
          """,
        inputSchema: [
          "type": "object",
          "properties": [
            "device": [
              "type": "string",
              "description": """
                A device type such as "iPhone 18 Pro", a simulator's name, or a UDID. Leave it out \
                for any iPhone or iPad.
                """,
            ]
          ],
        ])
    ) { arguments, _ in
      await answer {
        let request = SimulatorRequest(device: arguments["device"]?.stringValue, holder: holder)
        let device = try await client.takeSimulator(request)
        return "Borrowed \(device.name) (\(device.runtime)). UDID: \(device.id)"
      }
    }
    await server.addTool(
      Tool(
        name: "sim_release",
        description: "Return the simulator you borrowed, so that others can use it.",
        inputSchema: ["type": "object", "properties": [:]])
    ) { _, _ in
      await answer {
        let released = try await client.releaseSimulator(.heldBy(holder))
        return released.isEmpty
          ? "You hold no simulator." : "Returned \(released.joined(separator: ", "))."
      }
    }
    await server.addTool(
      Tool(
        name: "sim_status",
        description: "List the simulators on this Mac, who uses them, and how many wait for one.",
        inputSchema: ["type": "object", "properties": [:]])
    ) { _, _ in
      await answer { describe(try await client.simulators()) }
    }
  }

  private func answer(_ body: () async throws -> String) async -> CallTool.Result {
    do {
      return .text(try await body())
    } catch {
      return .error("\(error)")
    }
  }

  private func describe(_ overview: SimulatorOverview) -> String {
    let lines = overview.simulators.map { simulator in
      let use =
        switch simulator.availability {
        case .free: "free"
        case .lent(let other): other == holder ? "yours" : "in use by another agent"
        case .usedOutsideHanger: "in use outside Hanger"
        }
      return "\(simulator.device.name) | \(simulator.device.runtime) | \(use) | \(simulator.device.id)"
    }
    return (["NAME | RUNTIME | USE | UDID"] + lines + ["Waiting: \(overview.waiting.count)"])
      .joined(separator: "\n")
  }
}
