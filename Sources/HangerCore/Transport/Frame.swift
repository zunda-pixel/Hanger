import Foundation

/// The unit exchanged between Hanger processes.
///
/// On the wire: one kind byte, a big-endian `UInt32` payload length, then the payload.
public enum Frame: Sendable, Equatable {
  /// A JSON-encoded ``Request`` or ``Response``.
  case message(Data)
  /// Raw terminal bytes.
  case bytes(Data)

  static let headerLength = 5
  static let maximumPayloadLength = 16 * 1024 * 1024

  var payload: Data {
    switch self {
    case .message(let data), .bytes(let data): data
    }
  }

  func encoded() throws -> Data {
    let payload = payload
    guard payload.count <= Self.maximumPayloadLength else { throw TransportError.frameTooLarge }
    let kind: UInt8 =
      switch self {
      case .message: 0
      case .bytes: 1
      }
    var data = Data(capacity: Self.headerLength + payload.count)
    data.append(kind)
    withUnsafeBytes(of: UInt32(payload.count).bigEndian) { data.append(contentsOf: $0) }
    data.append(payload)
    return data
  }

  struct Header {
    let kind: UInt8
    let length: Int

    init(_ data: Data) throws {
      let bytes = [UInt8](data)
      guard bytes.count == Frame.headerLength, bytes[0] <= 1 else {
        throw TransportError.malformedFrame
      }
      kind = bytes[0]
      length = bytes[1...].reduce(0) { $0 << 8 | Int($1) }
      guard length <= Frame.maximumPayloadLength else { throw TransportError.frameTooLarge }
    }

    func frame(payload: Data) -> Frame {
      kind == 0 ? .message(payload) : .bytes(payload)
    }
  }
}

public enum TransportError: Error, Equatable, CustomStringConvertible {
  case malformedFrame
  case frameTooLarge
  case closed
  case unexpectedFrame

  public var description: String {
    switch self {
    case .malformedFrame: "Received a malformed frame."
    case .frameTooLarge: "A frame exceeds the size limit."
    case .closed: "The connection was closed."
    case .unexpectedFrame: "Received an unexpected reply."
    }
  }
}
