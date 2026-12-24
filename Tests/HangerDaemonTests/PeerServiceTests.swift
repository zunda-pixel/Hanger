import Foundation
import HangerCore
import Network
import Testing

@testable import HangerDaemon

@Suite(.timeLimit(.minutes(1))) struct PeerServiceTests {
  private struct Mac {
    let service: PeerService
    let paths: HangerPaths
    let task: Task<Void, Never>
  }

  private func withMacs(
    invitationLifetime: TimeInterval = 60,
    _ names: String...,
    body: ([Mac]) async throws -> Void
  ) async throws {
    var macs: [Mac] = []
    for name in names {
      let root = URL(filePath: "/tmp/hanger-peer-\(UUID().uuidString.prefix(8))")
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      let paths = HangerPaths(root: root)
      let service = PeerService(
        paths: paths, name: name, port: 0, invitationLifetime: invitationLifetime,
        listenerCheckInterval: .milliseconds(50), usesBonjour: false)
      macs.append(Mac(service: service, paths: paths, task: Task { await service.run() }))
    }
    let result: Result<Void, any Error>
    do { result = .success(try await body(macs)) } catch { result = .failure(error) }
    for mac in macs {
      mac.task.cancel()
      await mac.task.value
      try FileManager.default.removeItem(at: mac.paths.root)
    }
    try result.get()
  }

  private func address(_ invitation: Invitation) -> HostAddress {
    HostAddress(name: "127.0.0.1", port: invitation.port)
  }

  @Test func pairedMacsReachEachOther() async throws {
    try await withMacs("A", "B\u{1B}[31m") { macs in
      let (a, b) = (macs[0].service, macs[1].service)
      let invitation = try await b.invite()
      let host = try await a.pair(with: .address(address(invitation)), code: invitation.code)
      // Names come from the other Mac, so they must not be able to control the terminal.
      #expect(host.name == "B[31m")
      #expect(await a.hosts().map(\.isReachable) == [true])
      #expect(await b.hosts().map(\.host.name) == ["A"])
      #expect(await b.hosts().map(\.isReachable) == [true])

      for file in [macs[0].paths.identity, macs[0].paths.hosts] {
        let attributes = try FileManager.default.attributesOfItem(
          atPath: file.path(percentEncoded: false))
        #expect(attributes[.posixPermissions] as? Int == 0o600)
      }
      let reopened = PeerService(
        paths: macs[0].paths, name: "A", port: 0, invitationLifetime: 60, usesBonjour: false)
      try await reopened.open()
      #expect(await reopened.hosts().map(\.isReachable) == [true])
    }
  }

  @Test func aCodeWorksOnce() async throws {
    try await withMacs("A", "B", "C") { macs in
      let invitation = try await macs[1].service.invite()
      _ = try await macs[0].service.pair(with: .address(address(invitation)), code: invitation.code)
      await #expect(throws: (any Error).self) {
        try await macs[2].service.pair(with: .address(address(invitation)), code: invitation.code)
      }
      #expect(await macs[1].service.hosts().count == 1)
      #expect(await macs[2].service.hosts().isEmpty)
    }
  }

  @Test func aWrongCodeIsRefusedAndTheRightOneStillWorks() async throws {
    try await withMacs("A", "B") { macs in
      let invitation = try await macs[1].service.invite()
      await #expect(throws: PeerError.wrongCode) {
        try await macs[0].service.pair(with: .address(address(invitation)), code: PairingCode())
      }
      #expect(await macs[1].service.hosts().isEmpty)
      _ = try await macs[0].service.pair(with: .address(address(invitation)), code: invitation.code)
    }
  }

  @Test func anExpiredCodeIsRefused() async throws {
    try await withMacs(invitationLifetime: 0, "A", "B") { macs in
      let invitation = try await macs[1].service.invite()
      await #expect(throws: (any Error).self) {
        try await macs[0].service.pair(with: .address(address(invitation)), code: invitation.code)
      }
      #expect(await macs[1].service.hosts().isEmpty)
    }
  }

  @Test func aRemovedMacIsRefused() async throws {
    try await withMacs("A", "B") { macs in
      let (a, b) = (macs[0].service, macs[1].service)
      let invitation = try await b.invite()
      _ = try await a.pair(with: .address(address(invitation)), code: invitation.code)
      let host = try #require(await b.hosts().first?.host)
      _ = try await b.remove(host.id)
      #expect(await a.hosts().map(\.isReachable) == [false])
      // An open invitation lets strangers connect, but only to pair.
      _ = try await b.invite()
      #expect(await a.hosts().map(\.isReachable) == [false])
    }
  }

  private func isListening(at address: HostAddress) async -> Bool {
    let port = NWEndpoint.Port(rawValue: address.port) ?? .any
    let connection = FrameConnection(NWConnection(host: "127.0.0.1", port: port, using: .tcp))
    defer { connection.cancel() }
    return (try? await connection.start()) != nil
  }

  private func waitUntilClosed(_ address: HostAddress) async throws {
    while await isListening(at: address) { try await Task.sleep(for: .milliseconds(20)) }
  }

  @Test func listensOnlyWhileInvitingOrPaired() async throws {
    try await withMacs(invitationLifetime: 3, "A", "B") { macs in
      let (a, b) = (macs[0].service, macs[1].service)
      let unused = try await b.invite()
      #expect(await isListening(at: address(unused)))
      try await waitUntilClosed(address(unused))

      let invitation = try await b.invite()
      _ = try await a.pair(with: .address(address(invitation)), code: invitation.code)
      try await Task.sleep(for: .seconds(3.2))
      #expect(await isListening(at: address(invitation)))
      let host = try #require(await b.hosts().first?.host)
      #expect(await isListening(at: host.address))
      _ = try await b.remove(host.id)
      try await waitUntilClosed(address(invitation))
      _ = try await b.invite()
    }
  }

  @Test func strangersCannotUseUpConnections() async throws {
    try await withMacs("A", "B") { macs in
      let invitation = try await macs[1].service.invite()
      let port = try #require(NWEndpoint.Port(rawValue: invitation.port))
      // These connect without ever starting TLS.
      let strangers = (0..<100).map { _ in
        FrameConnection(NWConnection(host: "127.0.0.1", port: port, using: .tcp))
      }
      defer { strangers.forEach { $0.cancel() } }
      for stranger in strangers { try? await stranger.start() }
      try await Task.sleep(for: .milliseconds(200))
      #expect(macs[1].service.connectionCount == 32)
      strangers.forEach { $0.cancel() }
      while macs[1].service.connectionCount > 0 { try await Task.sleep(for: .milliseconds(20)) }
      _ = try await macs[0].service.pair(with: .address(address(invitation)), code: invitation.code)
    }
  }

  @Test(arguments: [PeerRequest.status, .request(.listSessions)])
  func strangersCannotHoldConnectionsAfterAnAnswer(_ request: PeerRequest) async throws {
    try await withMacs("B") { macs in
      let invitation = try await macs[0].service.invite()
      let port = try #require(NWEndpoint.Port(rawValue: invitation.port))
      var answered: [FrameConnection] = []
      defer { answered.forEach { $0.cancel() } }
      for _ in 0..<40 {
        let parameters = try PeerNetwork.parameters(identity: HostIdentity(), isServer: false) { _ in
          true
        }
        let stranger = FrameConnection(
          NWConnection(host: "127.0.0.1", port: port, using: parameters))
        do {
          try await stranger.start()
          try await stranger.send(request)
          if try await stranger.receive() != nil { answered.append(stranger) }
        } catch {
          stranger.cancel()
        }
      }
      #expect(answered.count == 32)
      #expect(macs[0].service.connectionCount == 32)
    }
  }

  @Test func strangersCannotSendLargeMessages() async throws {
    try await withMacs("B") { macs in
      let invitation = try await macs[0].service.invite()
      let port = try #require(NWEndpoint.Port(rawValue: invitation.port))
      let parameters = try PeerNetwork.parameters(identity: HostIdentity(), isServer: false) { _ in
        true
      }
      let connection = NWConnection(host: "127.0.0.1", port: port, using: parameters)
      let stranger = FrameConnection(connection)
      defer { stranger.cancel() }
      try await stranger.start()
      // Only the header, which promises 5000 bytes. It must be enough to be turned away.
      connection.send(content: Data([0, 0, 0, 0x13, 0x88]), completion: .idempotent)
      let start = ContinuousClock.now
      _ = try? await stranger.receive()
      #expect(ContinuousClock.now - start < .seconds(5))
    }
  }

  @Test func findsAMacAgainAfterItsAddressChanged() async throws {
    try await withMacs("A", "B") { macs in
      let (a, b) = (macs[0].service, macs[1].service)
      let invitation = try await b.invite()
      _ = try await a.pair(with: .address(address(invitation)), code: invitation.code)
      let host = try #require(await b.hosts().first?.host)
      try await b.store(
        PairedHost(
          id: host.id, name: host.name,
          address: HostAddress(name: "127.0.0.9", port: host.address.port)))
      #expect(await a.hosts().map(\.isReachable) == [true])
      #expect(await b.hosts().map(\.host) == [host])
    }
  }

  @Test func namesTheFileThatCannotBeRead() async throws {
    try await withMacs("A") { macs in
      try Data("{".utf8).write(to: macs[0].paths.hosts)
      let service = PeerService(
        paths: macs[0].paths, name: "A", port: 0, invitationLifetime: 60, usesBonjour: false)
      let error = await #expect(throws: PeerError.self) { try await service.open() }
      #expect(error?.description.contains("hosts.json could not be read") == true)
    }
  }

  @Test func aMacCannotPairWithItself() async throws {
    try await withMacs("A") { macs in
      let invitation = try await macs[0].service.invite()
      await #expect(throws: PeerError.isThisMac) {
        try await macs[0].service.pair(with: .address(address(invitation)), code: invitation.code)
      }
    }
  }

  @Test func ignoresAdvertisementsWithoutAFingerprint() {
    func found(_ name: String) -> NearbyHosts.Found {
      NearbyHosts.Found(name: name, endpoint: .hostPort(host: "127.0.0.1", port: 1))
    }
    let id = String(repeating: "a1", count: 32)
    let hosts = NearbyHosts.group([
      (id, found("B")), ("\u{1B}[31mX", found("C")), (id.uppercased(), found("D")), (id, found("A")),
    ])
    #expect(hosts == [id: [found("A"), found("B")]])
    let many = (0..<20).map { (id: id, found: found("\($0)")) }
    #expect(NearbyHosts.group(many)[id]?.count == 20)
  }

  @Test func findsTheRealMacAmongImpostors() async throws {
    try await withMacs("A", "B") { macs in
      let real = try await macs[0].service.invite()
      let impostor = try await macs[1].service.invite()
      let id = real.hostID
      // More impostors than are tried at once, before and after the real one.
      let endpoints = (Array(repeating: impostor.port, count: 20) + [real.port]).map {
        NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: $0) ?? .any)
      }
      for endpoints in [endpoints, endpoints.reversed()] {
        let connection = try await PeerNetwork.connect(to: endpoints, identity: HostIdentity()) {
          $0 == id
        }
        #expect(PeerNetwork.peerFingerprint(of: connection) == id)
        connection.cancel()
      }
    }
  }

  @Test func connectsByNameOverEitherIPVersion() async throws {
    try await withMacs("A", "B") { macs in
      let invitation = try await macs[1].service.invite()
      let target = PairingTarget.address(HostAddress(name: "localhost", port: invitation.port))
      _ = try await macs[0].service.pair(with: target, code: invitation.code)
      #expect(await macs[0].service.hosts().map(\.isReachable) == [true])
    }
  }

  @Test func remembersIPv4AddressesWithoutTheirInterface() {
    #expect(PeerNetwork.name(of: "192.168.0.2%lo0") == "192.168.0.2")
    #expect(PeerNetwork.name(of: "fe80::1%lo0") == "fe80::1%lo0")
  }

  @Test func aProofIsBoundToBothCertificatesAndTheRole() {
    let code = PairingCode()
    let proof = PairingProof(code: code, guestFingerprint: "a", inviterFingerprint: "b")
    let data = proof.proof(of: .guest, name: "A", port: 1)
    #expect(proof.isValid(data, of: .guest, name: "A", port: 1))
    #expect(!proof.isValid(data, of: .inviter, name: "A", port: 1))
    #expect(!proof.isValid(data, of: .guest, name: "A", port: 2))
    let relayed = PairingProof(code: code, guestFingerprint: "a", inviterFingerprint: "relay")
    #expect(!relayed.isValid(data, of: .guest, name: "A", port: 1))
  }

  @Test(arguments: [
    ("127.0.0.1", true), ("10.1.2.3", true), ("172.31.0.1", true), ("192.168.1.2", true),
    ("169.254.1.1", true), ("100.64.0.1", true), ("100.127.255.1", true), ("::1", true),
    ("fe80::1", true), ("fd7a:115c:a1e0::1", true), ("::ffff:192.168.1.2", true),
    ("8.8.8.8", false), ("172.32.0.1", false), ("100.128.0.1", false), ("192.169.0.1", false),
    ("2001:4860:4860::8888", false), ("::ffff:8.8.8.8", false),
  ])
  func onlyPrivateAddressesMayConnect(
    address: String,
    isAllowed: Bool
  ) {
    let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(address), port: 1)
    #expect(PeerNetwork.isAllowed(endpoint) == isAllowed)
  }
}
