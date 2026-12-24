public import Foundation

public struct TerminalSize: Codable, Sendable, Equatable {
  public var columns: UInt16
  public var rows: UInt16

  public init(
    columns: UInt16,
    rows: UInt16
  ) {
    self.columns = columns
    self.rows = rows
  }

  public static let standard = TerminalSize(columns: 80, rows: 24)
}

public enum Resume: Codable, Sendable, Equatable {
  case latest
  case conversation(String)
}

public struct SessionRequest: Codable, Sendable, Equatable {
  public var agent: AgentKind
  public var workingDirectory: String
  public var resume: Resume?
  public var arguments: [String]
  public var executable: String?
  public var size: TerminalSize

  public init(
    agent: AgentKind,
    workingDirectory: String,
    resume: Resume? = nil,
    arguments: [String] = [],
    executable: String? = nil,
    size: TerminalSize = .standard
  ) {
    self.agent = agent
    self.workingDirectory = workingDirectory
    self.resume = resume
    self.arguments = arguments
    self.executable = executable
    self.size = size
  }
}

public struct DaemonStatus: Codable, Sendable, Equatable {
  public let version: String
  public let processID: Int32

  public init(
    version: String,
    processID: Int32
  ) {
    self.version = version
    self.processID = processID
  }
}

public indirect enum Request: Codable, Sendable, Equatable {
  case status
  case createSession(SessionRequest)
  case listSessions
  case listSessionsEverywhere
  case stopSession(id: UUID)
  case reportActivity(sessionID: UUID, ActivityReport)
  case attach(id: UUID, size: TerminalSize)
  case listSimulators
  case takeSimulator(SimulatorRequest)
  case releaseSimulator(SimulatorRelease)
  case startJob(Job)
  case listJobs
  case listCommits(Repository)
  case createWorkspace(WorkspaceRequest)
  case listWorkspaces
  case run(RunRequest)
  case captureScreen(ScreenshotRequest)
  case readLog(LogRequest)
  case removeWorkspace(id: String, force: Bool)
  case measureResources
  case measureResourcesEverywhere
  case listHosts
  case listPairedHosts
  case listNearbyHosts
  case inviteHost
  case pairHost(PairingTarget, code: PairingCode)
  case removeHost(id: String)
  case relay(hostID: String, Request)
}

public enum AttachControl: Codable, Sendable, Equatable {
  case resize(TerminalSize)
}

public enum UploadControl: Codable, Sendable, Equatable {
  case finished
}

public enum Response: Codable, Sendable, Equatable {
  public static let unavailableToPeers = "This request is not available from another Mac."

  case status(DaemonStatus)
  case session(Session)
  case sessions([Session])
  case hostSessions([HostSessions])
  case exited(code: Int32)
  case simulators(SimulatorOverview)
  case simulator(SimulatorDevice)
  case released(simulatorIDs: [String])
  case jobStarted
  case jobWaiting
  case outputEnded
  case jobs(JobOverview)
  case commits([String])
  case workspace(Workspace)
  case workspaces([WorkspaceStatus])
  case resources(ResourceSnapshot)
  case hostResources([HostResources])
  case hosts([HostStatus])
  case pairedHosts([PairedHost])
  case nearbyHosts([NearbyHost])
  case host(PairedHost)
  case invitation(Invitation)
  case failure(message: String)
}
