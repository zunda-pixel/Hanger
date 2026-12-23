import Foundation
import HangerCore
import Network
import Security

enum PeerNetwork {
  private static let maximumAttemptCount = 16

  static func isAllowed(_ endpoint: NWEndpoint) -> Bool {
    guard case .hostPort(let host, _) = endpoint else { return false }
    switch host {
    case .ipv4(let address): return isPrivate([UInt8](address.rawValue))
    case .ipv6(let address):
      if let mapped = address.asIPv4 { return isPrivate([UInt8](mapped.rawValue)) }
      let bytes = [UInt8](address.rawValue)
      return address.isLoopback || address.isLinkLocal || bytes[0] & 0xFE == 0xFC
    default: return false
    }
  }

  static func name(of host: NWEndpoint.Host) -> String {
    let name = "\(host)"
    guard case .ipv4 = host else { return name }
    return String(name.prefix { $0 != "%" })
  }

  static func isLiteral(_ name: String) -> Bool {
    IPv4Address(name) != nil || IPv6Address(name) != nil
  }

  private static func isPrivate(_ bytes: [UInt8]) -> Bool {
    switch (bytes[0], bytes[1]) {
    case (127, _), (10, _), (172, 16...31), (192, 168), (169, 254), (100, 64...127): true
    default: false
    }
  }

  static func parameters(
    identity: HostIdentity,
    isServer: Bool,
    ipVersion: NWProtocolIP.Options.Version = .any,
    admits: @escaping @Sendable (String) -> Bool
  ) throws -> NWParameters {
    guard let local = sec_identity_create(try identity.secIdentity()) else {
      throw PeerError.unusableIdentity
    }
    let tls = NWProtocolTLS.Options()
    let options = tls.securityProtocolOptions
    sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
    sec_protocol_options_set_local_identity(options, local)
    sec_protocol_options_set_tls_resumption_enabled(options, false)
    sec_protocol_options_set_tls_tickets_enabled(options, false)
    sec_protocol_options_set_peer_authentication_required(options, true)
    if !isServer { unsafe sec_protocol_options_set_tls_server_name(options, "hanger") }
    sec_protocol_options_set_verify_block(
      options,
      { _, trust, complete in
        let chain = unsafe SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue())
        let leaf = (chain as? [SecCertificate])?.first
        complete(leaf.map { admits(fingerprint(of: $0)) } ?? false)
      }, DispatchQueue(label: "hanger.verify"))
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    tcp.enableKeepalive = true
    tcp.keepaliveIdle = 10
    tcp.keepaliveInterval = 5
    tcp.keepaliveCount = 3
    tcp.connectionDropTime = 30
    tcp.connectionTimeout = 10
    let parameters = NWParameters(tls: tls, tcp: tcp)
    let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options
    ip?.version = ipVersion
    return parameters
  }

  static func connect(
    to endpoints: [NWEndpoint],
    identity: HostIdentity,
    admits: @escaping @Sendable (String) -> Bool
  ) async throws -> NWConnection {
    var candidates = try endpoints.flatMap { endpoint in
      let versions: [NWProtocolIP.Options.Version] = isLiteral(endpoint) ? [.any] : [.v4, .v6]
      return try versions.map { version in
        NWConnection(
          to: endpoint,
          using: try parameters(
            identity: identity, isServer: false, ipVersion: version, admits: admits))
      }
    }[...]
    let timeLimit: Duration = candidates.count > maximumAttemptCount ? .seconds(2) : .seconds(60)
    return try await withThrowingTaskGroup(of: NWConnection.self) { group in
      func attemptNext() {
        guard let connection = candidates.popFirst() else { return }
        group.addTask {
          do {
            try await withDeadline(timeLimit) { try await FrameConnection(connection).start() }
            return connection
          } catch {
            connection.cancel()
            throw error
          }
        }
      }
      for _ in 0..<maximumAttemptCount { attemptNext() }
      var failure: any Error = TransportError.closed
      while let result = await group.nextResult() {
        switch result {
        case .success(let connection):
          group.cancelAll()
          while let late = await group.nextResult() { try? late.get().cancel() }
          return connection
        case .failure(let error):
          failure = error
          if !Task.isCancelled { attemptNext() }
        }
      }
      throw failure
    }
  }

  private static func isLiteral(_ endpoint: NWEndpoint) -> Bool {
    guard case .hostPort(let host, _) = endpoint else { return false }
    if case .name = host { return false }
    return true
  }

  static func peerFingerprint(of connection: NWConnection) -> String? {
    guard
      let metadata = connection.metadata(definition: NWProtocolTLS.definition)
        as? NWProtocolTLS.Metadata
    else { return nil }
    var fingerprints: [String] = []
    sec_protocol_metadata_access_peer_certificate_chain(metadata.securityProtocolMetadata) {
      unsafe fingerprints.append(fingerprint(of: sec_certificate_copy_ref($0).takeRetainedValue()))
    }
    return fingerprints.first
  }

  private static func fingerprint(of certificate: SecCertificate) -> String {
    HostIdentity.fingerprint(of: SecCertificateCopyData(certificate) as Data)
  }
}
