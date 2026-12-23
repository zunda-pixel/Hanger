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
        paths: paths, name: name, port: 0, invitationLifetime: invitationLifetime)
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
      let host = try await a.pair(with: address(invitation), code: invitation.code)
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
      let reopened = PeerService(paths: macs[0].paths, name: "A", port: 0)
      try await reopened.open()
      #expect(await reopened.hosts().map(\.isReachable) == [true])
    }
  }

  @Test func aCodeWorksOnce() async throws {
    try await withMacs("A", "B", "C") { macs in
      let invitation = try await macs[1].service.invite()
      _ = try await macs[0].service.pair(with: address(invitation), code: invitation.code)
      await #expect(throws: (any Error).self) {
        try await macs[2].service.pair(with: address(invitation), code: invitation.code)
      }
      #expect(await macs[1].service.hosts().count == 1)
      #expect(await macs[2].service.hosts().isEmpty)
    }
  }

  @Test func aWrongCodeIsRefusedAndTheRightOneStillWorks() async throws {
    try await withMacs("A", "B") { macs in
      let invitation = try await macs[1].service.invite()
      await #expect(throws: PeerError.wrongCode) {
        try await macs[0].service.pair(with: address(invitation), code: PairingCode())
      }
      #expect(await macs[1].service.hosts().isEmpty)
      _ = try await macs[0].service.pair(with: address(invitation), code: invitation.code)
    }
  }

  @Test func anExpiredCodeIsRefused() async throws {
    try await withMacs(invitationLifetime: 0, "A", "B") { macs in
      let invitation = try await macs[1].service.invite()
      await #expect(throws: (any Error).self) {
        try await macs[0].service.pair(with: address(invitation), code: invitation.code)
      }
      #expect(await macs[1].service.hosts().isEmpty)
    }
  }

  @Test func aRemovedMacIsRefused() async throws {
    try await withMacs("A", "B") { macs in
      let (a, b) = (macs[0].service, macs[1].service)
      let invitation = try await b.invite()
      _ = try await a.pair(with: address(invitation), code: invitation.code)
      let host = try #require(await b.hosts().first?.host)
      _ = try await b.remove(host.id)
      #expect(await a.hosts().map(\.isReachable) == [false])
      // An open invitation lets strangers connect, but only to pair.
      _ = try await b.invite()
      #expect(await a.hosts().map(\.isReachable) == [false])
    }
  }

  @Test func aMacCannotPairWithItself() async throws {
    try await withMacs("A") { macs in
      let invitation = try await macs[0].service.invite()
      await #expect(throws: PeerError.isThisMac) {
        try await macs[0].service.pair(with: address(invitation), code: invitation.code)
      }
    }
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
