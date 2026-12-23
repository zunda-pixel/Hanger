import Crypto
import Foundation
import HangerCore

struct PairingProof {
  enum Role: String {
    case guest
    case inviter
  }

  let code: PairingCode
  let guestFingerprint: String
  let inviterFingerprint: String

  func proof(
    of role: Role,
    name: String,
    port: UInt16
  ) -> Data {
    Data(HMAC<SHA256>.authenticationCode(for: transcript(role, name: name, port: port), using: key))
  }

  func isValid(
    _ proof: Data,
    of role: Role,
    name: String,
    port: UInt16
  ) -> Bool {
    HMAC<SHA256>.isValidAuthenticationCode(
      proof, authenticating: transcript(role, name: name, port: port), using: key)
  }

  private var key: SymmetricKey { SymmetricKey(data: Data(code.characters.utf8)) }

  private func transcript(
    _ role: Role,
    name: String,
    port: UInt16
  ) -> Data {
    let fields = [
      "hanger-pairing-1", role.rawValue, guestFingerprint, inviterFingerprint, String(port), name,
    ]
    return Data(fields.joined(separator: "\n").utf8)
  }
}
