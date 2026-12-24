import Foundation
import HangerClient
import HangerCore
import HangerLauncher

struct SessionDraft: Equatable, Sendable {
  enum Place: Equatable, Sendable {
    case automatic
    case thisMac
    case paired(id: String, name: String)
  }

  enum DraftError: Error, CustomStringConvertible {
    case noFolder
    case noLoad

    var description: String {
      switch self {
      case .noFolder: "Choose a folder first."
      case .noLoad: "No Mac reported its load. Choose one instead."
      }
    }
  }

  var agent = AgentKind.claude
  var folder: URL?
  var place = Place.thisMac {
    didSet { if place != oldValue { usesCopy = place != .thisMac } }
  }
  var usesCopy = false
  var branch = ""

  var explanation: String {
    if usesCopy {
      return "The copy includes changes you haven't committed. Your folder stays as it is."
    }
    return switch place {
    case .thisMac: "The agent works in the folder itself."
    case .automatic: "The agent works in the folder with the same path on the Mac that is chosen."
    case .paired(_, let name): "The agent works in the folder with the same path on \(name)."
    }
  }

  func start(
    on client: DaemonClient,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    accept: @Sendable () async -> Bool = { !Task.isCancelled },
    onEvent: @escaping @Sendable (CopyEvent) -> Void
  ) async throws -> StartedSession {
    guard let folder else { throw DraftError.noFolder }
    let hostID: String?
    switch place {
    case .thisMac: hostID = nil
    case .paired(let id, _): hostID = id
    case .automatic:
      guard let best = Placement.best(among: try await client.resourcesEverywhere()) else {
        throw DraftError.noLoad
      }
      hostID = best.host?.id
    }
    let client = client.on(hostID)
    let request = SessionRequest(agent: agent, workingDirectory: folder.directoryPath)
    let session: Session
    if usesCopy {
      let branch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
      session = try await client.startSession(
        request, inCopyOf: folder, branch: branch.isEmpty ? nil : branch,
        environment: environment, accept: accept, onEvent: onEvent)
    } else {
      session = try await client.startSession(request, accept: accept)
    }
    return StartedSession(id: session.id, hostID: hostID)
  }
}

struct StartedSession: Equatable, Sendable {
  let id: UUID
  let hostID: String?
}
