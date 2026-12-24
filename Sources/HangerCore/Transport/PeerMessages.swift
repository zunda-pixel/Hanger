public import Foundation

public struct PairingRequest: Codable, Sendable, Equatable {
  public var name: String
  public var port: UInt16
  public var proof: Data

  public init(
    name: String,
    port: UInt16,
    proof: Data
  ) {
    self.name = name
    self.port = port
    self.proof = proof
  }
}

public enum PeerRequest: Codable, Sendable, Equatable {
  case pair(PairingRequest)
  case status
  case request(Request)
}

public enum PeerResponse: Codable, Sendable, Equatable {
  case paired(name: String, proof: Data)
  case status(DaemonStatus)
  case failure(message: String)
}
