import HangerClient
import HangerCore
import Observation

struct HostOverview: Equatable {
  var resources: HostResources
  var sessions: [Session]?
}

@MainActor
@Observable
final class HostMonitor {
  enum State: Equatable {
    case loading
    case loaded([HostOverview])
    case failed(String)
  }

  private(set) var state = State.loading

  @ObservationIgnored private let interval: Duration
  @ObservationIgnored private let load: @Sendable () async throws -> [HostOverview]
  @ObservationIgnored private var known: [HostOverview] = []
  @ObservationIgnored private var polling: Task<Void, Never>?

  init(
    interval: Duration = .seconds(3),
    load: @escaping @Sendable () async throws -> [HostOverview]
  ) {
    self.interval = interval
    self.load = load
  }

  convenience init(client: DaemonClient) {
    self.init {
      async let resources = client.resourcesEverywhere()
      let sessions = try await client.sessionsEverywhere()
      return try await resources.map { host in
        HostOverview(
          resources: host,
          sessions: sessions.first { $0.host?.id == host.host?.id }?.sessions)
      }
    }
  }

  var hosts: [HostOverview] {
    guard case .loaded(let hosts) = state else { return [] }
    return hosts
  }

  var isActive: Bool {
    get { polling != nil }
    set {
      guard newValue != isActive else { return }
      polling?.cancel()
      polling = newValue ? Task { [weak self] in await Self.poll { self } } : nil
    }
  }

  func refresh() async {
    let new: State
    do {
      let hosts = keepingSessions(in: try await load())
      if !Task.isCancelled { known = hosts }
      new = .loaded(hosts)
    } catch {
      new = .failed("\(error)")
    }
    if !Task.isCancelled, new != state { state = new }
  }

  private func keepingSessions(in new: [HostOverview]) -> [HostOverview] {
    new.map { host in
      var host = host
      host.sessions =
        host.sessions
        ?? known.first { $0.resources.host?.id == host.resources.host?.id }?.sessions
      return host
    }
  }

  private static func poll(_ monitor: () -> HostMonitor?) async {
    while !Task.isCancelled, let current = monitor() {
      await current.refresh()
      try? await Task.sleep(for: current.interval)
    }
  }
}
