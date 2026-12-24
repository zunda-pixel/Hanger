public import Foundation

public struct PairedHost: Codable, Sendable, Identifiable, Equatable {
  public let id: String
  public var name: String
  public var address: HostAddress

  public init(
    id: String,
    name: String,
    address: HostAddress
  ) {
    self.id = id
    self.name = name
    self.address = address
  }
}

public struct HostStatus: Codable, Sendable, Equatable {
  public var host: PairedHost
  public var isReachable: Bool

  public init(
    host: PairedHost,
    isReachable: Bool
  ) {
    self.host = host
    self.isReachable = isReachable
  }
}

public struct HostSessions: Codable, Sendable, Equatable {
  public var host: PairedHost?
  public var sessions: [Session]?

  public init(
    host: PairedHost?,
    sessions: [Session]?
  ) {
    self.host = host
    self.sessions = sessions
  }
}

public struct NearbyHost: Codable, Sendable, Identifiable, Equatable {
  public let id: String
  public var name: String
  public var isPaired: Bool

  public init(
    id: String,
    name: String,
    isPaired: Bool
  ) {
    self.id = id
    self.name = name
    self.isPaired = isPaired
  }
}

public enum PairingTarget: Codable, Sendable, Equatable {
  case address(HostAddress)
  case nearby(id: String)
}

public struct HostAddress: Codable, Sendable, Equatable, CustomStringConvertible {
  public static let defaultPort: UInt16 = 7423
  public static let portVariable = "HANGER_PORT"

  public var name: String
  public var port: UInt16

  public init(
    name: String,
    port: UInt16 = defaultPort
  ) {
    self.name = name
    self.port = port
  }

  public init?(_ text: String) {
    let name: Substring
    let port: Substring?
    if text.hasPrefix("["), let end = text.firstIndex(of: "]") {
      name = text[text.index(after: text.startIndex)..<end]
      let rest = text[text.index(after: end)...]
      guard rest.isEmpty || rest.hasPrefix(":") else { return nil }
      port = rest.isEmpty ? nil : rest.dropFirst()
    } else {
      let parts = text.split(separator: ":", omittingEmptySubsequences: false)
      name = parts.count == 2 ? parts[0] : text[...]
      port = parts.count == 2 ? parts[1] : nil
    }
    guard !name.isEmpty, !name.contains(where: { $0.isWhitespace || "[]".contains($0) }) else { return nil }
    self.name = String(name)
    if let port {
      guard let number = UInt16(port), number > 0 else { return nil }
      self.port = number
    } else {
      self.port = Self.defaultPort
    }
  }

  public var description: String {
    let name = name.contains(":") ? "[\(name)]" : name
    return port == Self.defaultPort ? name : "\(name):\(port)"
  }
}

public struct Invitation: Codable, Sendable, Equatable {
  public let hostID: String
  public let code: PairingCode
  public let port: UInt16
  public let expiresAt: Date

  public init(
    hostID: String,
    code: PairingCode,
    port: UInt16,
    expiresAt: Date
  ) {
    self.hostID = hostID
    self.code = code
    self.port = port
    self.expiresAt = expiresAt
  }
}

public struct PairingCode: Codable, Sendable, Equatable, CustomStringConvertible {
  public static let length = 16
  private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

  public let characters: String

  public init() {
    characters = String((0..<Self.length).map { _ in Self.alphabet.randomElement() ?? "0" })
  }

  public init?(_ text: String) {
    let characters = text.uppercased().filter { $0 != "-" && !$0.isWhitespace }
      .map { character -> Character in
        switch character {
        case "O": "0"
        case "I", "L": "1"
        default: character
        }
      }
    guard characters.count == Self.length, characters.allSatisfy(Self.alphabet.contains) else {
      return nil
    }
    self.characters = String(characters)
  }

  public var description: String {
    stride(from: 0, to: Self.length, by: 4).map { String(characters.dropFirst($0).prefix(4)) }
      .joined(separator: "-")
  }
}
