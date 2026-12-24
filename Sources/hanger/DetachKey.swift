import Foundation

enum DetachKey {
  static let name = "Control-]"

  private static let control = 4
  private static let locks = 64 | 128

  static func inputBeforeDetach(in input: Data) -> Data? {
    let bytes = [UInt8](input)
    for index in bytes.indices {
      if bytes[index] == 0x1D || isEncodedKey(bytes[index...]) { return Data(bytes[..<index]) }
    }
    return nil
  }

  private static func isEncodedKey(_ bytes: ArraySlice<UInt8>) -> Bool {
    guard bytes.starts(with: [0x1B, UInt8(ascii: "[")]) else { return false }
    let body = bytes.dropFirst(2)
    let parameters = body.prefix { (0x30...0x3B).contains($0) }
    guard parameters.endIndex < body.endIndex else { return false }
    let fields = String(decoding: parameters, as: UTF8.self)
      .split(separator: ";", omittingEmptySubsequences: false)
      .map { $0.split(separator: ":", omittingEmptySubsequences: false) }
    switch body[parameters.endIndex] {
    case UInt8(ascii: "u"):
      guard fields.count >= 2, fields[0].first == "93" else { return false }
      let isPress = fields[1].count < 2 || fields[1][1] == "1"
      return isPress && isControl(fields[1].first)
    case UInt8(ascii: "~"):
      return fields.count == 3 && fields[0] == ["27"] && fields[2] == ["93"]
        && isControl(fields[1].first)
    default:
      return false
    }
  }

  private static func isControl(_ modifiers: Substring?) -> Bool {
    guard let value = modifiers.flatMap({ Int($0) }), value > 0 else { return false }
    return (value - 1) & ~locks == control
  }
}
