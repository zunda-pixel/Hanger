import Crypto
import Foundation
import HangerCore
import Security
import SwiftASN1
import X509

struct HostIdentity: Sendable {
  let certificate: Data
  private let privateKey: Data

  var fingerprint: String { Self.fingerprint(of: certificate) }

  static func fingerprint(of certificate: Data) -> String {
    SHA256.hash(data: certificate).map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
  }

  static func isFingerprint(_ text: String) -> Bool {
    text.utf8.count == SHA256.byteCount * 2
      && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
  }

  init() throws {
    let key = P256.Signing.PrivateKey()
    let name = try DistinguishedName { CommonName("Hanger") }
    let now = Date()
    let certificate = try Certificate(
      version: .v3,
      serialNumber: Certificate.SerialNumber(),
      publicKey: Certificate.PublicKey(key.publicKey),
      notValidBefore: now.addingTimeInterval(-86_400),
      notValidAfter: now.addingTimeInterval(20 * 365 * 86_400),
      issuer: name,
      subject: name,
      extensions: Certificate.Extensions(),
      issuerPrivateKey: Certificate.PrivateKey(key))
    var serializer = DER.Serializer()
    try serializer.serialize(certificate)
    self.certificate = Data(serializer.serializedBytes)
    privateKey = key.x963Representation
  }

  private init(
    certificate: Data,
    privateKey: Data
  ) {
    self.certificate = certificate
    self.privateKey = privateKey
  }

  static func load(from paths: HangerPaths) throws -> HostIdentity {
    if let stored = try PrivateFile.decode(Stored.self, from: paths.identity) {
      return HostIdentity(certificate: stored.certificate, privateKey: stored.privateKey)
    }
    let identity = try HostIdentity()
    let stored = Stored(certificate: identity.certificate, privateKey: identity.privateKey)
    try PrivateFile.write(JSONEncoder().encode(stored), to: paths.identity)
    return identity
  }

  func secIdentity() throws -> SecIdentity {
    let attributes = [
      kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate,
    ]
    guard
      let key = SecKeyCreateWithData(privateKey as CFData, attributes as CFDictionary, nil),
      let certificate = SecCertificateCreateWithData(nil, certificate as CFData),
      let identity = SecIdentityCreate(nil, certificate, key)
    else { throw PeerError.unusableIdentity }
    return identity
  }

  private struct Stored: Codable {
    var certificate: Data
    var privateKey: Data
  }
}
