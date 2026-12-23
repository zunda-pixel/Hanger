import Darwin
import Foundation
public import HangerCore
import Network
import Synchronization

struct PeerError: Error, Equatable, CustomStringConvertible {
  let description: String

  static let unusableIdentity = Self(description: "This Mac's Hanger certificate could not be used.")
  static let wrongCode = Self(
    description: "The code is wrong or has expired. Run `hanger host invite` on the other Mac again.")
  static let isThisMac = Self(description: "That address is this Mac itself.")
  static let notPaired = Self(description: "The Macs are not paired.")
  static let timedOut = Self(description: "The other Mac did not answer in time.")
  static let notNearby = Self(
    description: "That Mac is no longer on the local network. Run `hanger host invite` on it again.")
  static func cannotBrowse(_ error: any Error) -> Self {
    Self(
      description: """
        Could not look for Macs on the local network. Check that hangerd is allowed in System \
        Settings > Privacy & Security > Local Network, or pair by address. (\(error))
        """)
  }
  static func unknownHost(_ id: String) -> Self { Self(description: "No paired Mac has the ID \(id).") }
  static func isPublic(_ target: String) -> Self {
    Self(
      description: """
        \(target) is not on the local network or Tailscale. Use the Mac's .local name, or its \
        Tailscale name.
        """)
  }
  static func unreadable(
    _ url: URL,
    _ error: any Error
  ) -> Self {
    Self(
      description: """
        \(url.path(percentEncoded: false)) could not be read. Move it away and pair your Macs again. \
        (\(error))
        """)
  }
  static func unreachable(
    _ target: String,
    _ error: any Error
  ) -> Self {
    Self(
      description: """
        Could not connect to \(target). Check the address, and that `hanger host invite` is \
        waiting there. (\(error))
        """)
  }
  static func cannotListen(
    _ port: UInt16,
    _ error: any Error
  ) -> Self {
    Self(
      description: """
        Could not listen on port \(port). To use another one, start hangerd with HANGER_PORT set. \
        (\(error))
        """)
  }
}

public actor PeerService {
  private struct Admission {
    var hosts: [PairedHost] = []
    var invitation: Invitation?
    var connectionCount = 0

    var activeInvitation: Invitation? {
      invitation.flatMap { $0.expiresAt > Date() ? $0 : nil }
    }

    func isPaired(_ fingerprint: String) -> Bool { hosts.contains { $0.id == fingerprint } }
  }

  private struct Listening {
    let listener: NWListener
    let port: UInt16
    let closed: AsyncStream<Void>
  }

  static let invitationLifetime: TimeInterval = 600
  private static let requestDeadline: Duration = .seconds(10)
  private static let maximumNameLength = 64
  private static let maximumConnectionCount = 32
  private static let maximumMessageLength = 4096

  private let paths: HangerPaths
  private let name: String
  private let requestedPort: UInt16
  private let invitationLifetime: TimeInterval
  private let listenerCheckInterval: Duration
  private let usesBonjour: Bool
  private let admission = Mutex(Admission())
  private let incoming = AsyncStream.makeStream(of: NWConnection.self)
  private var loadedIdentity: HostIdentity?
  private var listening: Task<Listening, any Error>?
  private var closing: Task<Void, Never>?
  private var listenerUses = 0
  private var browserUses = 0
  private var nearby: NearbyHosts?

  public init(
    paths: HangerPaths,
    name: String? = nil,
    port: UInt16 = HostAddress.defaultPort
  ) {
    self.init(
      paths: paths, name: name ?? Foundation.Host.current().localizedName ?? "Mac", port: port,
      invitationLifetime: Self.invitationLifetime)
  }

  init(
    paths: HangerPaths,
    name: String,
    port: UInt16,
    invitationLifetime: TimeInterval,
    listenerCheckInterval: Duration = .seconds(10),
    usesBonjour: Bool = true
  ) {
    self.paths = paths
    self.name = Self.printable(name)
    requestedPort = port
    self.invitationLifetime = invitationLifetime
    self.listenerCheckInterval = listenerCheckInterval
    self.usesBonjour = usesBonjour
  }

  func open() throws {
    guard let hosts = try PrivateFile.decode([PairedHost].self, from: paths.hosts) else { return }
    admission.withLock { $0.hosts = hosts }
  }

  func run() async {
    await withDiscardingTaskGroup { group in
      group.addTask { await self.keepListening() }
      for await connection in incoming.stream {
        group.addTask { await self.serve(connection) }
      }
      group.cancelAll()
    }
    stopListening()
    stopBrowsing()
  }

  func invite() async throws -> Invitation {
    listenerUses += 1
    defer { finishUsingListener() }
    let port = try await listen()
    let invitation = Invitation(
      hostName: name, code: PairingCode(), port: port, expiresAt: Date().addingTimeInterval(invitationLifetime))
    admission.withLock { $0.invitation = invitation }
    return invitation
  }

  func pair(
    with target: PairingTarget,
    code: PairingCode
  ) async throws -> PairedHost {
    let identity = try identity()
    listenerUses += 1
    defer { finishUsingListener() }
    let port = try await listen()
    let endpoint: NWEndpoint
    let expected: String?
    let targetName: String
    let usesIPv4: Bool
    switch target {
    case .address(let address):
      (endpoint, expected, targetName) = (Self.endpoint(address), nil, address.description)
      usesIPv4 = !PeerNetwork.isLiteral(address.name)
    case .nearby(let id):
      guard let found = try await browse()?.find(id) else { throw PeerError.notNearby }
      (endpoint, expected, targetName) = (found.endpoint, id, Self.printable(found.name))
      usesIPv4 = true
    }
    return try await withDeadline(Self.requestDeadline) { [self] in
      let connection = NWConnection(
        to: endpoint,
        using: try PeerNetwork.parameters(
          identity: identity, isServer: false, usesIPv4: usesIPv4
        ) { expected == nil || $0 == expected })
      let frames = FrameConnection(connection)
      defer { frames.cancel() }
      do {
        try await frames.start()
      } catch {
        throw PeerError.unreachable(targetName, error)
      }
      guard let remote = connection.currentPath?.remoteEndpoint, PeerNetwork.isAllowed(remote),
        case .hostPort(let remoteHost, let remotePort) = remote
      else { throw PeerError.isPublic(targetName) }
      guard let fingerprint = PeerNetwork.peerFingerprint(of: connection) else {
        throw PeerError.notPaired
      }
      guard fingerprint != identity.fingerprint else { throw PeerError.isThisMac }
      let proof = PairingProof(
        code: code, guestFingerprint: identity.fingerprint, inviterFingerprint: fingerprint)
      let response: PeerResponse
      do {
        try await frames.send(
          PeerRequest.pair(
            PairingRequest(
              name: name, port: port, proof: proof.proof(of: .guest, name: name, port: port))))
        response = try await frames.receive(PeerResponse.self, limit: Self.maximumMessageLength)
      } catch {
        throw PeerError.wrongCode
      }
      switch response {
      case .paired(let name, let answer):
        guard proof.isValid(answer, of: .inviter, name: name, port: remotePort.rawValue) else {
          throw PeerError.wrongCode
        }
        let address =
          switch target {
          case .address(let address): address
          case .nearby: HostAddress(name: PeerNetwork.name(of: remoteHost), port: remotePort.rawValue)
          }
        let host = PairedHost(id: fingerprint, name: Self.printable(name), address: address)
        try await store(host)
        return host
      case .failure(let message): throw PeerError(description: Self.printable(message, limit: 500))
      case .status: throw TransportError.unexpectedFrame
      }
    }
  }

  func hosts() async -> [HostStatus] {
    let hosts = admission.withLock(\.hosts)
    return await withTaskGroup { group in
      for (index, host) in hosts.enumerated() {
        group.addTask { (index, HostStatus(host: host, isReachable: await self.isReachable(host))) }
      }
      var statuses: [(Int, HostStatus)] = []
      for await status in group { statuses.append(status) }
      return statuses.sorted { $0.0 < $1.0 }.map(\.1)
    }
  }

  func nearbyHosts() async throws -> [NearbyHost] {
    browserUses += 1
    defer {
      browserUses -= 1
      stopBrowsingIfUnused()
    }
    let own = try identity().fingerprint
    let found = try await browse()?.settled() ?? [:]
    let paired = Set(admission.withLock(\.hosts).map(\.id))
    return found.filter { $0.key != own }
      .map { NearbyHost(id: $0, name: Self.printable($1.name), isPaired: paired.contains($0)) }
      .sorted { ($0.name, $0.id) < ($1.name, $1.id) }
  }

  @discardableResult
  private func browse() -> NearbyHosts? {
    if usesBonjour, nearby == nil { nearby = NearbyHosts() }
    return nearby
  }

  func remove(_ id: String) throws -> PairedHost {
    guard let host = admission.withLock({ $0.hosts.first { $0.id == id } }) else {
      throw PeerError.unknownHost(id)
    }
    try save(admission.withLock(\.hosts).filter { $0.id != id })
    stopListeningIfUnused()
    return host
  }

  private func isReachable(_ host: PairedHost) async -> Bool {
    do {
      guard case .status = try await request(.status, to: host) else { return false }
      return true
    } catch {
      return false
    }
  }

  private func request(
    _ request: PeerRequest,
    to host: PairedHost
  ) async throws -> PeerResponse {
    if let found = nearby?[host.id] {
      do {
        return try await self.request(request, to: host, at: found.endpoint, usesIPv4: true)
      } catch {
      }
    }
    return try await self.request(
      request, to: host, at: Self.endpoint(host.address),
      usesIPv4: !PeerNetwork.isLiteral(host.address.name))
  }

  private func request(
    _ request: PeerRequest,
    to host: PairedHost,
    at endpoint: NWEndpoint,
    usesIPv4: Bool
  ) async throws -> PeerResponse {
    let parameters = try PeerNetwork.parameters(
      identity: identity(), isServer: false, usesIPv4: usesIPv4
    ) { $0 == host.id }
    return try await withDeadline(.seconds(3)) {
      let connection = FrameConnection(NWConnection(to: endpoint, using: parameters))
      defer { connection.cancel() }
      try await connection.start()
      try await connection.send(request)
      return try await connection.receive(PeerResponse.self, limit: Self.maximumMessageLength)
    }
  }

  nonisolated var connectionCount: Int { admission.withLock(\.connectionCount) }

  private nonisolated func reserveConnection() -> Bool {
    admission.withLock {
      guard $0.connectionCount < Self.maximumConnectionCount else { return false }
      $0.connectionCount += 1
      return true
    }
  }

  private func serve(_ connection: NWConnection) async {
    defer { admission.withLock { $0.connectionCount -= 1 } }
    let frames = FrameConnection(connection)
    defer { frames.cancel() }
    try? await withDeadline(Self.requestDeadline) { [self] in
      try await frames.start()
      guard let fingerprint = PeerNetwork.peerFingerprint(of: connection) else { return }
      let response: PeerResponse
      try await updateAddress(of: fingerprint, to: connection.endpoint)
      switch try await frames.receive(PeerRequest.self, limit: Self.maximumMessageLength) {
      case .pair(let request):
        do {
          response = try await accept(request, from: fingerprint, at: connection.endpoint)
        } catch {
          response = .failure(message: "\(error)")
        }
      case .status:
        response =
          admission.withLock { $0.isPaired(fingerprint) }
          ? .status(DaemonStatus(version: HangerVersion.current, processID: getpid()))
          : .failure(message: "\(PeerError.notPaired)")
      }
      try await frames.send(response)
      _ = try await frames.receive(limit: 0)
    }
  }

  private func accept(
    _ request: PairingRequest,
    from fingerprint: String,
    at endpoint: NWEndpoint
  ) async throws -> PeerResponse {
    let identity = try identity()
    guard let invitation = admission.withLock(\.activeInvitation) else { throw PeerError.wrongCode }
    let proof = PairingProof(
      code: invitation.code, guestFingerprint: fingerprint,
      inviterFingerprint: identity.fingerprint)
    guard
      proof.isValid(request.proof, of: .guest, name: request.name, port: request.port),
      case .hostPort(let remote, _) = endpoint
    else { throw PeerError.wrongCode }
    try store(
      PairedHost(
        id: fingerprint, name: Self.printable(request.name),
        address: HostAddress(name: PeerNetwork.name(of: remote), port: request.port)))
    admission.withLock { $0.invitation = nil }
    return .paired(
      name: name, proof: proof.proof(of: .inviter, name: name, port: invitation.port))
  }

  private func updateAddress(
    of fingerprint: String,
    to endpoint: NWEndpoint
  ) throws {
    guard case .hostPort(let remote, _) = endpoint,
      var host = admission.withLock({ $0.hosts.first { $0.id == fingerprint } }),
      PeerNetwork.isLiteral(host.address.name), host.address.name != PeerNetwork.name(of: remote)
    else { return }
    host.address.name = PeerNetwork.name(of: remote)
    try store(host)
  }

  private func identity() throws -> HostIdentity {
    if let loadedIdentity { return loadedIdentity }
    let identity = try HostIdentity.load(from: paths)
    loadedIdentity = identity
    return identity
  }

  func store(_ host: PairedHost) throws {
    var hosts = admission.withLock(\.hosts)
    if let index = hosts.firstIndex(where: { $0.id == host.id }) {
      hosts[index] = host
    } else {
      hosts.append(host)
    }
    try save(hosts)
  }

  private func save(_ hosts: [PairedHost]) throws {
    try PrivateFile.write(JSONEncoder().encode(hosts), to: paths.hosts)
    admission.withLock { $0.hosts = hosts }
  }

  private func keepListening() async {
    while !Task.isCancelled {
      if isListenerNeeded {
        if nearby?.failure != nil { stopBrowsing() }
        browse()
        do {
          _ = try await listen()
        } catch {
          FileHandle.standardError.write(Data("\(error)\n".utf8))
        }
      } else {
        stopListeningIfUnused()
      }
      try? await Task.sleep(for: listenerCheckInterval)
    }
  }

  private var isListenerNeeded: Bool {
    listenerUses > 0 || admission.withLock { !$0.hosts.isEmpty || $0.activeInvitation != nil }
  }

  private func finishUsingListener() {
    listenerUses -= 1
    stopListeningIfUnused()
  }

  private func stopListeningIfUnused() {
    if !isListenerNeeded { stopListening() }
    stopBrowsingIfUnused()
  }

  private func listen() async throws -> UInt16 {
    let task: Task<Listening, any Error>
    if let listening {
      task = listening
    } else {
      let identity = try identity()
      task = Task { [closing] in
        await closing?.value
        return try await self.startListener(identity)
      }
      listening = task
    }
    do {
      return try await task.value.port
    } catch {
      if listening == task { listening = nil }
      throw PeerError.cannotListen(requestedPort, error)
    }
  }

  private func startListener(_ identity: HostIdentity) async throws -> Listening {
    let parameters = try PeerNetwork.parameters(identity: identity, isServer: true) {
      [weak self] fingerprint in
      self?.admission.withLock { $0.isPaired(fingerprint) || $0.activeInvitation != nil } ?? false
    }
    let port = NWEndpoint.Port(rawValue: requestedPort) ?? .any
    let listener = try NWListener(using: parameters, on: port)
    if usesBonjour {
      listener.service = NearbyHosts.service(name: name, id: identity.fingerprint)
    }
    listener.newConnectionHandler = { [weak self, incoming] connection in
      if PeerNetwork.isAllowed(connection.endpoint), self?.reserveConnection() == true {
        incoming.continuation.yield(connection)
      } else {
        connection.cancel()
      }
    }
    let (closed, closedContinuation) = AsyncStream.makeStream(of: Void.self)
    let states = AsyncThrowingStream<Void, any Error> { continuation in
      listener.stateUpdateHandler = { [weak self] state in
        switch state {
        case .ready:
          continuation.yield()
          continuation.finish()
        case .waiting(let error), .failed(let error):
          continuation.finish(throwing: error)
          listener.cancel()
          Task { await self?.forget(listener) }
        case .cancelled:
          continuation.finish(throwing: CancellationError())
          closedContinuation.finish()
        default: break
        }
      }
      listener.start(queue: DispatchQueue(label: "hanger.peers"))
    }
    for try await _ in states { break }
    guard let port = listener.port?.rawValue else { throw TransportError.closed }
    return Listening(listener: listener, port: port, closed: closed)
  }

  private func forget(_ listener: NWListener) async {
    guard let task = listening, let current = try? await task.value else { return }
    if current.listener === listener, listening == task { stopListening() }
  }

  private func stopBrowsingIfUnused() {
    if !isListenerNeeded && browserUses == 0 { stopBrowsing() }
  }

  private func stopBrowsing() {
    nearby?.stop()
    nearby = nil
  }

  private func stopListening() {
    guard let task = listening else { return }
    listening = nil
    closing = Task {
      guard let listening = try? await task.value else { return }
      listening.listener.cancel()
      for await _ in listening.closed {}
    }
  }

  private static func endpoint(_ address: HostAddress) -> NWEndpoint {
    .hostPort(
      host: NWEndpoint.Host(address.name),
      port: NWEndpoint.Port(rawValue: address.port) ?? .any)
  }

  private static func printable(
    _ text: String,
    limit: Int = maximumNameLength
  ) -> String {
    let scalars = text.unicodeScalars.filter {
      switch $0.properties.generalCategory {
      case .control, .format, .lineSeparator, .paragraphSeparator: false
      default: true
      }
    }
    return String(String(String.UnicodeScalarView(scalars)).prefix(limit))
  }
}

func withDeadline<Value: Sendable>(
  _ duration: Duration,
  _ operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
  try await withThrowingTaskGroup(of: Value.self) { group in
    group.addTask { try await operation() }
    group.addTask {
      try await Task.sleep(for: duration)
      throw PeerError.timedOut
    }
    defer { group.cancelAll() }
    guard let value = try await group.next() else { throw PeerError.timedOut }
    return value
  }
}
