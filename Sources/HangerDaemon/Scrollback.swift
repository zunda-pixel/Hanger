import Foundation

/// The most recent terminal output of a session.
struct Scrollback {
  let capacity: Int
  private var data = Data()
  private var isTruncated = false

  init(capacity: Int = 2 * 1024 * 1024) {
    self.capacity = capacity
  }

  mutating func append(_ chunk: Data) {
    data.append(chunk)
    // Trim in bulk, so that a busy session does not move the whole buffer for every chunk.
    if data.count > capacity + capacity / 4 {
      data = Data(data.suffix(capacity))
      isTruncated = true
    }
  }

  /// Output that is safe to send to a terminal that has just attached.
  var replay: Data {
    var bytes = [UInt8](data)[...]
    if isTruncated {
      // The cut may be inside an escape sequence or a character.
      bytes = bytes.drop { $0 != 0x0A && $0 != 0x1B }
    }
    return Self.removingQueries(from: bytes)
  }

  /// Drops sequences that ask the terminal a question.
  ///
  /// The terminal would answer again on every attach, and the agent would read that as typing.
  static func removingQueries(from bytes: ArraySlice<UInt8>) -> Data {
    var result = Data(capacity: bytes.count)
    var index = bytes.startIndex
    while index < bytes.endIndex {
      guard bytes[index] == 0x1B else {
        let end = bytes[index...].firstIndex(of: 0x1B) ?? bytes.endIndex
        result.append(contentsOf: bytes[index..<end])
        index = end
        continue
      }
      let end = endOfSequence(in: bytes, from: index)
      let sequence = bytes[index..<end]
      if !isQuery(sequence) { result.append(contentsOf: sequence) }
      index = end
    }
    return result
  }

  private static func endOfSequence(in bytes: ArraySlice<UInt8>, from start: Int) -> Int {
    guard start + 1 < bytes.endIndex else { return bytes.endIndex }
    var index = start + 2
    switch bytes[start + 1] {
    case UInt8(ascii: "["):
      while index < bytes.endIndex {
        if (0x40...0x7E).contains(bytes[index]) { return index + 1 }
        // A control character means the sequence was cut short.
        if bytes[index] < 0x20 { return index }
        index += 1
      }
      return bytes.endIndex
    case UInt8(ascii: "]"), UInt8(ascii: "P"), UInt8(ascii: "_"), UInt8(ascii: "^"):
      while index < bytes.endIndex {
        if bytes[index] == 0x07 { return index + 1 }
        if bytes[index] == 0x1B {
          let isTerminator = index + 1 < bytes.endIndex && bytes[index + 1] == UInt8(ascii: "\\")
          return isTerminator ? index + 2 : index
        }
        index += 1
      }
      return bytes.endIndex
    default:
      return index
    }
  }

  private static func isQuery(_ sequence: ArraySlice<UInt8>) -> Bool {
    guard sequence.count >= 3, let last = sequence.last else { return false }
    let body = sequence.dropFirst(2)
    let first = body.first
    switch sequence[sequence.startIndex + 1] {
    case UInt8(ascii: "["):
      switch last {
      // Device attributes and status or cursor position reports.
      case UInt8(ascii: "c"), UInt8(ascii: "n"): return true
      // Terminal version. Without ">", this sets the cursor shape or LEDs.
      case UInt8(ascii: "q"): return first == UInt8(ascii: ">")
      // Kitty keyboard flags. Other prefixes set them.
      case UInt8(ascii: "u"): return first == UInt8(ascii: "?")
      // Mode report.
      case UInt8(ascii: "p"): return body.dropLast().last == UInt8(ascii: "$")
      // Window reports. Other parameters move, resize or name the window.
      case UInt8(ascii: "t"):
        let parameter = body.prefix { (0x30...0x39).contains($0) }
        return ["11", "13", "14", "15", "16", "18", "19", "20", "21"]
          .contains(String(decoding: parameter, as: UTF8.self))
      default: return false
      }
    case UInt8(ascii: "]"):
      // Colour and clipboard queries carry a lone "?" as a parameter.
      let text = body.prefix { $0 != 0x07 && $0 != 0x1B }
      return text.split(separator: UInt8(ascii: ";")).dropFirst().contains { $0.elementsEqual([0x3F]) }
    case UInt8(ascii: "P"):
      return body.starts(with: Array("+q".utf8)) || body.starts(with: Array("$q".utf8))
    case UInt8(ascii: "_"):
      // Kitty graphics support check.
      return first == UInt8(ascii: "G")
        && String(decoding: body.prefix(64), as: UTF8.self).contains("a=q")
    default:
      return false
    }
  }
}
