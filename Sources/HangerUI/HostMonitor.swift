import HangerClient
import HangerCore
import Observation

@MainActor
@Observable
final class HostMonitor {
  enum State: Equatable {
    case loading
    case loaded([HostResources])
    case failed(String)
  }

  private(set) var state = State.loading

  @ObservationIgnored private let interval: Duration
  @ObservationIgnored private let load: @Sendable () async throws -> [HostResources]
  @ObservationIgnored private var polling: Task<Void, Never>?

  init(
    interval: Duration = .seconds(3),
    load: @escaping @Sendable () async throws -> [HostResources]
  ) {
    self.interval = interval
    self.load = load
  }

  convenience init(client: DaemonClient) {
    self.init { try await client.resourcesEverywhere() }
  }

  var hosts: [HostResources] {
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
      new = .loaded(try await load())
    } catch {
      new = .failed("\(error)")
    }
    if !Task.isCancelled, new != state { state = new }
  }

  private static func poll(_ monitor: () -> HostMonitor?) async {
    while !Task.isCancelled, let current = monitor() {
      await current.refresh()
      try? await Task.sleep(for: current.interval)
    }
  }
}
