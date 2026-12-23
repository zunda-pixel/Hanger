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
  static func unknownHost(_ id: String) -> Self { Self(description: "No paired Mac has the ID \(id).") }
  static func unreachable(
    _ address: HostAddress,
    _ error: any Error
  ) -> Self {
    Self(
      description: """
        Could not connect to \(address). Check the address, and that `hanger host invite` is \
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

    var activeInvitation: Invitation? {
      invitation.flatMap { $0.expiresAt > Date() ? $0 : nil }
    }

    func isPaired(_ fingerprint: String) -> Bool { hosts.contains { $0.id == fingerprint } }
  }

  private struct Listening {
    let listener: NWListener
    let port: UInt16
  }

  static let invitationLifetime: TimeInterval = 600
  private static let requestDeadline: Duration = .seconds(10)
  private static let maximumNameLength = 64

  private let paths: HangerPaths
  private let name: String
  private let requestedPort: UInt16
  private let invitationLifetime: TimeInterval
  private let admission = Mutex(Admission())
  private let incoming = AsyncStream.makeStream(of: NWConnection.self)
  private var loadedIdentity: HostIdentity?
  private var listening: Task<Listening, any Error>?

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
    invitationLifetime: TimeInterval
  ) {
    self.paths = paths
    self.name = Self.printable(name)
    requestedPort = port
    self.invitationLifetime = invitationLifetime
  }

  func open() throws {
    guard let data = try PrivateFile.read(paths.hosts) else { return }
    let hosts = try JSONDecoder().decode([PairedHost].self, from: data)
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
  }

  func invite() async throws -> Invitation {
    let port = try await listen()
    let invitation = Invitation(
      code: PairingCode(), port: port, expiresAt: Date().addingTimeInterval(invitationLifetime))
    admission.withLock { $0.invitation = invitation }
    return invitation
  }

  func pair(
    with address: HostAddress,
    code: PairingCode
  ) async throws -> PairedHost {
    let identity = try identity()
    let port = try await listen()
    return try await withDeadline(Self.requestDeadline) { [self] in
      let connection = NWConnection(
        to: Self.endpoint(address),
        using: try PeerNetwork.parameters(identity: identity, isServer: false) { _ in true })
      let frames = FrameConnection(connection)
      defer { frames.cancel() }
      do {
        try await frames.start()
      } catch {
        throw PeerError.unreachable(address, error)
      }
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
        response = try await frames.receive(PeerResponse.self)
      } catch {
        throw PeerError.wrongCode
      }
      switch response {
      case .paired(let name, let answer):
        guard proof.isValid(answer, of: .inviter, name: name, port: address.port) else {
          throw PeerError.wrongCode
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

  func remove(_ id: String) throws -> PairedHost {
    guard let host = admission.withLock({ $0.hosts.first { $0.id == id } }) else {
      throw PeerError.unknownHost(id)
    }
    try save(admission.withLock(\.hosts).filter { $0.id != id })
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
    let parameters = try PeerNetwork.parameters(identity: identity(), isServer: false) {
      $0 == host.id
    }
    return try await withDeadline(.seconds(3)) {
      let connection = FrameConnection(
        NWConnection(to: Self.endpoint(host.address), using: parameters))
      defer { connection.cancel() }
      try await connection.start()
      try await connection.send(request)
      return try await connection.receive(PeerResponse.self)
    }
  }

  private func serve(_ connection: NWConnection) async {
    let frames = FrameConnection(connection)
    defer { frames.cancel() }
    try? await withDeadline(Self.requestDeadline) { [self] in
      try await frames.start()
      guard let fingerprint = PeerNetwork.peerFingerprint(of: connection) else { return }
      let response: PeerResponse
      switch try await frames.receive(PeerRequest.self) {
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
      _ = try await frames.receive()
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
        address: HostAddress(name: "\(remote)", port: request.port)))
    admission.withLock { $0.invitation = nil }
    return .paired(
      name: name, proof: proof.proof(of: .inviter, name: name, port: invitation.port))
  }

  private func identity() throws -> HostIdentity {
    if let loadedIdentity { return loadedIdentity }
    let identity = try HostIdentity.load(from: paths)
    loadedIdentity = identity
    return identity
  }

  private func store(_ host: PairedHost) throws {
    try save(admission.withLock(\.hosts).filter { $0.id != host.id } + [host])
  }

  private func save(_ hosts: [PairedHost]) throws {
    try PrivateFile.write(JSONEncoder().encode(hosts), to: paths.hosts)
    admission.withLock { $0.hosts = hosts }
  }

  private func keepListening() async {
    while !Task.isCancelled {
      let isNeeded = admission.withLock { !$0.hosts.isEmpty || $0.activeInvitation != nil }
      if isNeeded {
        do {
          _ = try await listen()
        } catch {
          FileHandle.standardError.write(Data("\(error)\n".utf8))
        }
      }
      try? await Task.sleep(for: .seconds(10))
    }
  }

  private func listen() async throws -> UInt16 {
    if let listening { return try await listening.value.port }
    let identity = try identity()
    let task = Task { try await self.startListener(identity) }
    listening = task
    do {
      return try await task.value.port
    } catch {
      listening = nil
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
    listener.newConnectionHandler = { [incoming] connection in
      if PeerNetwork.isAllowed(connection.endpoint) {
        incoming.continuation.yield(connection)
      } else {
        connection.cancel()
      }
    }
    let states = AsyncThrowingStream<Void, any Error> { continuation in
      listener.stateUpdateHandler = { [weak self] state in
        switch state {
        case .ready:
          continuation.yield()
          continuation.finish()
        case .waiting(let error), .failed(let error):
          continuation.finish(throwing: error)
          listener.cancel()
          Task { await self?.stopListening() }
        case .cancelled: continuation.finish(throwing: CancellationError())
        default: break
        }
      }
      listener.start(queue: DispatchQueue(label: "hanger.peers"))
    }
    for try await _ in states { break }
    guard let port = listener.port?.rawValue else { throw TransportError.closed }
    return Listening(listener: listener, port: port)
  }

  private func stopListening() {
    guard let task = listening else { return }
    listening = nil
    Task { try? await task.value.listener.cancel() }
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
