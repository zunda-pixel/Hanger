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
  static func offline(
    _ host: PairedHost,
    _ error: any Error
  ) -> Self {
    Self(
      description: """
        \(host.name) could not be reached. Check that it is awake and running hangerd. (\(error))
        """)
  }
  static func noAnswer(_ host: PairedHost) -> Self {
    Self(
      description: """
        \(host.name) closed the connection without answering. If it no longer lists this Mac in \
        `hanger host list`, pair the two again.
        """)
  }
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

  typealias Responder = @Sendable (Request, FrameConnection) async throws -> Void

  private struct Listening {
    let listener: NWListener
    let port: UInt16
    let closed: AsyncStream<Void>
  }

  static let invitationLifetime: TimeInterval = 600
  private static let requestDeadline: Duration = .seconds(10)
  private static let connectDeadline: Duration = .seconds(5)
  private static let reachDeadline: Duration = .seconds(3)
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
  private var active: [String: [UUID: FrameConnection]] = [:]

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

  func run(
    respond: @escaping Responder = { _, connection in
      try await connection.send(Response.failure(message: "Unavailable."))
    }
  ) async {
    await withDiscardingTaskGroup { group in
      group.addTask { await self.keepListening() }
      for await connection in incoming.stream {
        group.addTask { await self.serve(connection, respond: respond) }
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
      hostID: try identity().fingerprint, code: PairingCode(), port: port,
      expiresAt: Date().addingTimeInterval(invitationLifetime))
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
    let endpoints: [NWEndpoint]
    let expected: String?
    let targetName: String
    switch target {
    case .address(let address):
      (endpoints, expected, targetName) = ([Self.endpoint(address)], nil, address.description)
    case .nearby(let id):
      let found = try await browse()?.find(id) ?? []
      guard let first = found.first else { throw PeerError.notNearby }
      (endpoints, expected, targetName) = (found.map(\.endpoint), id, Self.printable(first.name))
    }
    return try await withDeadline(Self.requestDeadline) { [self] in
      let connection: NWConnection
      do {
        connection = try await PeerNetwork.connect(to: endpoints, identity: identity) {
          expected == nil || $0 == expected
        }
      } catch {
        throw PeerError.unreachable(targetName, error)
      }
      let frames = FrameConnection(connection)
      defer { frames.cancel() }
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
          case .nearby:
            HostAddress(name: PeerNetwork.name(of: remoteHost), port: remotePort.rawValue)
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
    await onEachHost { HostStatus(host: $0, isReachable: await self.isReachable($0)) }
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
      .map {
        NearbyHost(
          id: $0, name: Self.printable($1.first?.name ?? ""), isPaired: paired.contains($0))
      }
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
    for connection in (active[id] ?? [:]).values { connection.cancel() }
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
    try await withDeadline(Self.reachDeadline) { [self] in
      let connection = try await connect(to: host)
      defer { connection.cancel() }
      try await connection.send(request)
      return try await connection.receive(PeerResponse.self, limit: Self.maximumMessageLength)
    }
  }

  private func connect(to host: PairedHost) async throws -> FrameConnection {
    let endpoints = (nearby?[host.id] ?? []).map(\.endpoint) + [Self.endpoint(host.address)]
    return FrameConnection(
      try await PeerNetwork.connect(to: endpoints, identity: identity()) { $0 == host.id })
  }

  nonisolated var pairedHosts: [PairedHost] { admission.withLock(\.hosts) }

  func relay(
    _ request: Request,
    from client: FrameConnection,
    to id: String
  ) async throws {
    guard let host = admission.withLock({ $0.hosts.first { $0.id == id } }) else {
      throw PeerError.unknownHost(id)
    }
    let peer: FrameConnection
    do {
      peer = try await withDeadline(Self.connectDeadline) { try await self.connect(to: host) }
    } catch {
      throw PeerError.offline(host, error)
    }
    defer { peer.cancel() }
    guard isPaired(id) else { throw PeerError.unknownHost(id) }
    try await whileActive(peer, with: id) {
      try await Self.join(client, peer, sending: request, to: host)
    }
  }

  private static func join(
    _ client: FrameConnection,
    _ peer: FrameConnection,
    sending request: Request,
    to host: PairedHost
  ) async throws {
    do {
      try await peer.send(PeerRequest.request(request))
    } catch {
      throw PeerError.noAnswer(host)
    }
    try await withThrowingTaskGroup(of: Bool.self) { group in
      group.addTask {
        while let frame = try await client.receive() {
          do { try await peer.send(frame) } catch { return false }
        }
        return true
      }
      group.addTask {
        guard var frame = try? await peer.receive() else {
          try await client.send(Response.failure(message: "\(PeerError.noAnswer(host))"))
          return true
        }
        while true {
          try await client.send(frame)
          guard let next = try await peer.receive() else { return true }
          frame = next
        }
      }
      defer { group.cancelAll() }
      while let isFinished = try await group.next(), !isFinished {}
    }
  }

  private func whileActive(
    _ connection: FrameConnection,
    with id: String,
    _ operation: @Sendable () async throws -> Void
  ) async throws {
    let key = UUID()
    active[id, default: [:]][key] = connection
    defer {
      active[id]?[key] = nil
      if active[id]?.isEmpty == true { active[id] = nil }
    }
    try await operation()
  }

  func sessions() async -> [HostSessions] {
    await onEachHost { host in
      guard case .success(.sessions(let sessions)) = await self.answer(to: .listSessions, from: host) else {
        return HostSessions(host: host, sessions: nil)
      }
      return HostSessions(host: host, sessions: sessions)
    }
  }

  func resources() async -> [HostResources] {
    await onEachHost { host in
      guard let answer = await self.answer(to: .measureResources, from: host) else {
        return HostResources(host: host, isReachable: false, resources: nil)
      }
      guard case .success(.resources(let resources)) = answer else {
        return HostResources(host: host, resources: nil)
      }
      return HostResources(host: host, resources: resources)
    }
  }

  private func answer(
    to request: Request,
    from host: PairedHost
  ) async -> Result<Response, any Error>? {
    try? await withDeadline(Self.reachDeadline) { [self] in
      let connection = try await connect(to: host)
      defer { connection.cancel() }
      do {
        try await connection.send(PeerRequest.request(request))
        return .success(try await connection.receive(Response.self))
      } catch {
        return .failure(error)
      }
    }
  }

  private func onEachHost<Value: Sendable>(
    _ operation: @escaping @Sendable (PairedHost) async -> Value
  ) async -> [Value] {
    let hosts = admission.withLock(\.hosts)
    return await withTaskGroup { group in
      for (index, host) in hosts.enumerated() {
        group.addTask { (index, await operation(host)) }
      }
      var values: [(Int, Value)] = []
      for await value in group { values.append(value) }
      return values.sorted { $0.0 < $1.0 }.map(\.1)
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

  private nonisolated func releaseConnection() {
    admission.withLock { $0.connectionCount -= 1 }
  }

  private func serve(
    _ connection: NWConnection,
    respond: @escaping Responder
  ) async {
    let frames = FrameConnection(connection)
    defer { frames.cancel() }
    var isCounted = true
    defer { if isCounted { releaseConnection() } }
    guard let (fingerprint, request) = try? await firstRequest(on: connection) else { return }
    if case .request(let request) = request, isPaired(fingerprint) {
      releaseConnection()
      isCounted = false
      await serve(request, from: fingerprint, on: frames, respond: respond)
      return
    }
    try? await withDeadline(Self.requestDeadline) { [self] in
      let response: PeerResponse
      do {
        switch request {
        case .pair(let request):
          response = try await accept(request, from: fingerprint, at: connection.endpoint)
        case .status, .request:
          guard isPaired(fingerprint) else { throw PeerError.notPaired }
          response = .status(DaemonStatus(version: HangerVersion.current, processID: getpid()))
        }
      } catch {
        response = .failure(message: "\(error)")
      }
      try await frames.send(response)
      _ = try await frames.receive(limit: 0)
    }
  }

  private func firstRequest(on connection: NWConnection) async throws -> (String, PeerRequest) {
    return try await withDeadline(Self.requestDeadline) { [self] in
      let frames = FrameConnection(connection)
      try await frames.start()
      guard let fingerprint = PeerNetwork.peerFingerprint(of: connection) else {
        throw PeerError.notPaired
      }
      try await updateAddress(of: fingerprint, to: connection.endpoint)
      let limit = isPaired(fingerprint) ? Frame.maximumPayloadLength : Self.maximumMessageLength
      return (fingerprint, try await frames.receive(PeerRequest.self, limit: limit))
    }
  }

  private func serve(
    _ request: Request,
    from fingerprint: String,
    on frames: FrameConnection,
    respond: Responder
  ) async {
    try? await whileActive(frames, with: fingerprint) {
      try await respond(request, frames)
      try await withDeadline(Self.requestDeadline) { while try await frames.receive() != nil {} }
    }
  }

  private nonisolated func isPaired(_ fingerprint: String) -> Bool {
    admission.withLock { $0.isPaired(fingerprint) }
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
