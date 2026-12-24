import Foundation
import HangerCore

struct SessionSummary: Equatable, Identifiable {
  let id: UUID
  let hostID: String?
  let agent: AgentKind
  let title: String
  let status: String
  let state: SessionState
  let directory: String

  init(
    _ session: Session,
    on host: PairedHost?
  ) {
    id = session.id
    hostID = host?.id
    agent = session.agent
    title =
      session.repositoryName ?? URL(filePath: session.workingDirectory).lastPathComponent
    directory = session.workingDirectory
    state = session.state
    let activity =
      switch session.state {
      case .running: "Working"
      case .waitingForInput: "Waiting for you"
      case .exited(let code): code == 0 ? "Finished" : "Exited (\(code))"
      }
    status = "\(session.agent.title) · \(activity)"
  }
}

extension AgentKind {
  var title: String {
    switch self {
    case .claude: "Claude Code"
    case .codex: "Codex"
    }
  }
}
