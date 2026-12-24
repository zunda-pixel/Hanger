public import ArgumentParser
public import HangerCore

@main
struct HangerCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "hanger",
    abstract: "Run coding agents across your Macs and share their simulators.",
    version: HangerVersion.current,
    subcommands: [SessionCommand.self, SimulatorCommand.self, MCPCommand.self, DaemonCommand.self]
  )
}

extension AgentKind: ExpressibleByArgument {}
