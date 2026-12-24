public import ArgumentParser
public import HangerCore

@main
struct HangerCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "hanger",
    abstract: "Run coding agents across your Macs and share their simulators.",
    version: HangerVersion.current,
    subcommands: [
      SessionCommand.self, WorkspaceCommand.self, SimulatorCommand.self, RunCommand.self,
      JobCommand.self, HostCommand.self,
      MCPCommand.self, HookCommand.self, DaemonCommand.self,
    ]
  )
}

extension AgentKind: ExpressibleByArgument {}
extension AgentActivity: ExpressibleByArgument {}
