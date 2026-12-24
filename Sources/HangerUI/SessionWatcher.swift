import Foundation
import HangerClient
import HangerCore
import os

struct SessionNotice: Equatable {
  let row: SidebarRow.ID
  let title: String
  let body: String

  init?(
    _ session: Session,
    on host: PairedHost?
  ) {
    let summary = SessionSummary(session, on: host)
    switch session.state {
    case .running: return nil
    case .waitingForInput: title = "\(summary.title) is waiting for you"
    case .exited(0): title = "\(summary.title) finished"
    case .exited(let code): title = "\(summary.title) exited (\(code))"
    }
    row = .session(session.id, host: host?.id ?? HostSummary.localID)
    body = host.map { "\(session.agent.title) on \($0.name)" } ?? session.agent.title
  }
}

@MainActor
protocol SessionNotifier: AnyObject {
  func prepare()
  func post(_ notice: SessionNotice)
  func withdraw(_ row: SidebarRow.ID)
}

@MainActor
final class SessionWatcher {
  private let interval: Duration
  private let load: @Sendable () async throws -> [HostSessions]
  private let notifier: any SessionNotifier
  private var states: [String: [UUID: SessionState]] = [:]
  private var expectedEnds: Set<UUID> = []
  private var isPrepared = false
  private(set) var problem: String?
  private let logger = Logger(subsystem: "io.github.zunda-pixel.Hanger", category: "sessions")
  private var watching: Task<Void, Never>?
  private var activity: (any NSObjectProtocol)?

  var isViewing: (SidebarRow.ID) -> Bool = { _ in false }

  init(
    interval: Duration = .seconds(5),
    notifier: any SessionNotifier,
    load: @escaping @Sendable () async throws -> [HostSessions]
  ) {
    self.interval = interval
    self.notifier = notifier
    self.load = load
  }

  convenience init(
    client: DaemonClient,
    notifier: any SessionNotifier
  ) {
    self.init(notifier: notifier) { try await client.sessionsEverywhere() }
  }

  isolated deinit {
    watching?.cancel()
    keepAwake(false)
  }

  func start() {
    guard watching == nil else { return }
    watching = Task { [weak self, interval] in
      while !Task.isCancelled {
        await self?.refresh()
        try? await Task.sleep(for: interval)
      }
    }
  }

  func expectEnd(of id: UUID) { expectedEnds.insert(id) }

  func forgetExpectedEnd(of id: UUID) { expectedEnds.remove(id) }

  func viewed(_ row: SidebarRow.ID) { notifier.withdraw(row) }

  func refresh() async {
    do {
      let hosts = try await load()
      guard !Task.isCancelled else { return }
      problem = nil
      update(hosts)
    } catch {
      guard !Task.isCancelled else { return }
      record("\(error)")
    }
  }

  private func record(_ new: String) {
    guard new != problem else { return }
    problem = new
    logger.error("Sessions can't be watched, so nothing is notified: \(new, privacy: .public)")
  }

  private func update(_ hosts: [HostSessions]) {
    let ids = Set(hosts.map { $0.host?.id ?? HostSummary.localID })
    for (host, sessions) in states where !ids.contains(host) {
      states[host] = nil
      for id in sessions.keys { notifier.withdraw(.session(id, host: host)) }
    }
    for host in hosts {
      if let sessions = host.sessions { update(sessions, on: host.host) }
    }
    let hasWork = states.values.contains { $0.values.contains(where: \.isAlive) }
    if hasWork, !isPrepared {
      isPrepared = true
      notifier.prepare()
    }
    keepAwake(hasWork)
  }

  private func update(
    _ sessions: [Session],
    on host: PairedHost?
  ) {
    let hostID = host?.id ?? HostSummary.localID
    let previous = states[hostID]
    states[hostID] = Dictionary(sessions.map { ($0.id, $0.state) }) { $1 }
    guard let previous else {
      for session in sessions where session.state == .running {
        notifier.withdraw(.session(session.id, host: hostID))
      }
      return
    }
    for id in previous.keys where states[hostID]?[id] == nil {
      notifier.withdraw(.session(id, host: hostID))
    }
    for session in sessions where session.state != previous[session.id] ?? .running {
      report(session, on: host)
    }
  }

  private func report(
    _ session: Session,
    on host: PairedHost?
  ) {
    let row = SidebarRow.ID.session(session.id, host: host?.id ?? HostSummary.localID)
    let isExpected = !session.state.isAlive && expectedEnds.remove(session.id) != nil
    if let notice = SessionNotice(session, on: host), !isExpected, !isViewing(row) {
      notifier.post(notice)
    } else {
      notifier.withdraw(row)
    }
  }

  private func keepAwake(_ isNeeded: Bool) {
    if isNeeded, activity == nil {
      activity = ProcessInfo.processInfo.beginActivity(
        options: .userInitiatedAllowingIdleSystemSleep, reason: "Watching sessions")
    } else if !isNeeded, let current = activity {
      ProcessInfo.processInfo.endActivity(current)
      activity = nil
    }
  }
}
