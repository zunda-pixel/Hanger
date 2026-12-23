import Foundation
import HangerCore
import Network
import Synchronization

final class NearbyHosts: Sendable {
  struct Found: Sendable, Equatable {
    let name: String
    let endpoint: NWEndpoint
  }

  private struct State {
    var found: [String: [Found]] = [:]
    var failure: NWError?
  }

  static let serviceType = "_hanger._tcp"
  private static let idKey = "id"
  private static let maximumHostCount = 256
  private static let maximumEndpointCount = 4
  private static let settlingTime: Duration = .milliseconds(1500)

  private let browser = NWBrowser(
    for: .bonjourWithTXTRecord(type: serviceType, domain: nil), using: .tcp)
  private let state = Mutex(State())
  private let startedAt = ContinuousClock.now

  init() {
    browser.stateUpdateHandler = { [weak self] state in
      switch state {
      case .waiting(let error), .failed(let error):
        self?.state.withLock { $0 = State(failure: error) }
      case .ready: self?.state.withLock { $0.failure = nil }
      default: break
      }
    }
    browser.browseResultsChangedHandler = { [weak self] results, _ in
      let found = results.compactMap { result -> (id: String, found: Found)? in
        guard case .bonjour(let record) = result.metadata, let id = record[Self.idKey],
          case .service(let name, _, _, _) = result.endpoint
        else { return nil }
        return (id, Found(name: name, endpoint: result.endpoint))
      }
      self?.state.withLock { $0.found = Self.group(found) }
    }
    browser.start(queue: DispatchQueue(label: "hanger.browser"))
  }

  static func group(_ advertisements: [(id: String, found: Found)]) -> [String: [Found]] {
    var hosts: [String: [Found]] = [:]
    for (id, found) in advertisements.sorted(by: { $0.found.name < $1.found.name })
    where HostIdentity.isFingerprint(id) {
      guard hosts[id] != nil || hosts.count < maximumHostCount else { continue }
      if hosts[id, default: []].count < maximumEndpointCount { hosts[id, default: []].append(found) }
    }
    return hosts
  }

  static func service(
    name: String,
    id: String
  ) -> NWListener.Service {
    NWListener.Service(name: name, type: serviceType, txtRecord: NWTXTRecord([idKey: id]))
  }

  subscript(id: String) -> [Found] { state.withLock { $0.found[id] ?? [] } }

  var failure: NWError? { state.withLock(\.failure) }

  func find(_ id: String) async throws -> [Found] {
    for _ in 0..<60 {
      let found = self[id]
      if !found.isEmpty { return found }
      try await Task.sleep(for: .milliseconds(50))
    }
    return []
  }

  func settled() async throws -> [String: [Found]] {
    try await Task.sleep(until: startedAt + Self.settlingTime)
    return try state.withLock {
      if let failure = $0.failure { throw PeerError.cannotBrowse(failure) }
      return $0.found
    }
  }

  func stop() { browser.cancel() }
}
