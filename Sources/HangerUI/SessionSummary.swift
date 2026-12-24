import Foundation
import HangerCore

struct SessionSummary: Equatable, Identifiable {
  let id: UUID
  let hostID: String?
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
    title = URL(filePath: session.workingDirectory).lastPathComponent
    directory = session.workingDirectory
    state = session.state
    let agent =
      switch session.agent {
      case .claude: "Claude Code"
      case .codex: "Codex"
      }
    let activity =
      switch session.state {
      case .running: "Working"
      case .waitingForInput: "Waiting for you"
      case .exited(let code): code == 0 ? "Finished" : "Exited (\(code))"
      }
    status = "\(agent) · \(activity)"
  }
}
