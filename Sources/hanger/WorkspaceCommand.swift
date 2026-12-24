import ArgumentParser
import Foundation
import HangerClient
import HangerCore
import HangerLauncher

struct WorkspaceCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "workspace",
    abstract: "List and remove the copies of your repositories that sessions work in.",
    subcommands: [List.self, Remove.self]
  )

  struct List: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List a Mac's workspaces.")

    @Option(help: "The paired Mac to ask, by name or ID.")
    var on: String?

    func run() async throws {
      let workspaces = try await HostTable.client(on: on).workspaces()
      print(workspaces.isEmpty ? "No workspaces." : WorkspaceTable.render(workspaces))
    }
  }

  struct Remove: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Delete a workspace.",
      discussion: "Files that Git ignores are deleted without asking.")

    @Argument(help: "The workspace's ID, or the start of it.")
    var id: String

    @Option(help: "The paired Mac it is on, by name or ID.")
    var on: String?

    @Flag(help: "Delete it even if it has work that is saved nowhere else.")
    var force = false

    func run() async throws {
      let client = try await HostTable.client(on: on)
      let workspace = try WorkspaceTable.find(id, in: try await client.workspaces())
      _ = try await client.removeWorkspace(workspace.id, force: force)
      print("Removed workspace \(workspace.id).")
    }
  }
}

enum WorkspaceTable {
  static func render(_ workspaces: [WorkspaceStatus]) -> String {
    Columns.align(
      [["ID", "REPOSITORY", "BRANCH", "STATE", "SIZE", "PATH"]]
        + workspaces.map {
          [
            $0.workspace.id, $0.workspace.repository.name,
            $0.workspace.purpose == .builds ? "(for builds)" : $0.workspace.branch,
            $0.isInUse ? "in use" : "idle", $0.byteCount.formatted(.byteCount(style: .file)),
            $0.workspace.path,
          ]
        })
  }

  static func find(
    _ prefix: String,
    in workspaces: [WorkspaceStatus]
  ) throws -> Workspace {
    let matches = workspaces.map(\.workspace).filter {
      !prefix.isEmpty && $0.id.hasPrefix(prefix.lowercased())
    }
    guard let match = matches.first else {
      throw ValidationError("No workspace's ID starts with “\(prefix)”.")
    }
    guard matches.count == 1 else {
      throw ValidationError("Several workspaces' IDs start with “\(prefix)”. Give more of it.")
    }
    return match
  }

  static func describe(_ event: CopyEvent) -> String {
    switch event {
    case .leavingOut(let paths):
      "Not sent, as Git tracks them separately: \(paths.joined(separator: ", "))"
    case .sending(let repository, let byteCount):
      "Sending \(repository) (\(byteCount.formatted(.byteCount(style: .file))))…"
    }
  }
}
