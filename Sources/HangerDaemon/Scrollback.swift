import Foundation

struct Scrollback {
  private static let reportingModes: Set<String> = ["1004", "2048"]

  let capacity: Int
  private var data = Data()
  private var modes = TerminalModes()

  init(capacity: Int = 2 * 1024 * 1024) {
    self.capacity = capacity
  }

  mutating func append(_ chunk: Data) {
    data.append(chunk)
    if data.count > capacity + capacity / 4 {
      let bytes = [UInt8](data)
      let start = bytes.count - capacity
      let cut = bytes[start...].firstIndex { $0 == 0x0A || $0 == 0x1B } ?? start
      Self.forEachSequence(in: bytes[..<cut]) { modes.apply($0) }
      data = Data(bytes[cut...])
    }
  }

  var replay: Data {
    Self.removingSideEffects(from: [UInt8](modes.sequences + data)[...])
  }

  static func removingSideEffects(from bytes: ArraySlice<UInt8>) -> Data {
    let lastReportingModes = lastReportingModes(in: bytes)
    var result = Data(capacity: bytes.count)
    var index = bytes.startIndex
    while index < bytes.endIndex {
      guard bytes[index] == 0x1B else {
        let end = bytes[index...].firstIndex(of: 0x1B) ?? bytes.endIndex
        result.append(contentsOf: bytes[index..<end].lazy.filter { $0 != 0x07 })
        index = end
        continue
      }
      let end = endOfSequence(in: bytes, from: index)
      let sequence = bytes[index..<end]
      if let modes = privateModes(in: sequence), !reportingModes.isDisjoint(with: modes) {
        let kept = modes.filter {
          !reportingModes.contains($0) || lastReportingModes[$0] == sequence.startIndex
        }
        if !kept.isEmpty, let final = sequence.last {
          result.append(Data("\u{1B}[?\(kept.joined(separator: ";"))".utf8))
          result.append(final)
        }
      } else if !isQuery(sequence), !isNotification(sequence) {
        result.append(silencingGraphics(sequence))
      }
      index = end
    }
    return result
  }

  private static func lastReportingModes(in bytes: ArraySlice<UInt8>) -> [String: Int] {
    var last: [String: Int] = [:]
    forEachSequence(in: bytes) { sequence in
      if sequence.elementsEqual("\u{1B}c".utf8) { last = [:] }
      for mode in privateModes(in: sequence) ?? [] where reportingModes.contains(mode) {
        last[mode] = sequence.startIndex
      }
    }
    return last
  }

  private static func privateModes(in sequence: ArraySlice<UInt8>) -> [String]? {
    guard sequence.starts(with: "\u{1B}[?".utf8),
      let final = sequence.last, final == UInt8(ascii: "h") || final == UInt8(ascii: "l")
    else { return nil }
    return String(decoding: sequence.dropFirst(3).dropLast(), as: UTF8.self)
      .split(separator: ";").map(String.init)
  }

  private static func silencingGraphics(_ sequence: ArraySlice<UInt8>) -> Data {
    guard sequence.starts(with: "\u{1B}_G".utf8), sequence.last == UInt8(ascii: "\\") else {
      return Data(sequence)
    }
    let content = sequence.dropFirst(3).dropLast(2)
    let control = content.prefix { $0 != UInt8(ascii: ";") }
    let keys = String(decoding: control, as: UTF8.self)
      .split(separator: ",").filter { !$0.hasPrefix("q=") }
    return Data("\u{1B}_G\((keys + ["q=2"]).joined(separator: ","))".utf8)
      + sequence[control.endIndex...]
  }

  private static func forEachSequence(
    in bytes: ArraySlice<UInt8>,
    _ body: (ArraySlice<UInt8>) -> Void
  ) {
    var index = bytes.startIndex
    while let start = bytes[index...].firstIndex(of: 0x1B) {
      index = endOfSequence(in: bytes, from: start)
      body(bytes[start..<index])
    }
  }

  private static func isNotification(_ sequence: ArraySlice<UInt8>) -> Bool {
    ["52", "9", "99", "777", "5522"].contains { sequence.starts(with: Array("\u{1B}]\($0);".utf8)) }
  }

  private static func endOfSequence(
    in bytes: ArraySlice<UInt8>,
    from start: Int
  ) -> Int {
    guard start + 1 < bytes.endIndex else { return bytes.endIndex }
    var index = start + 2
    switch bytes[start + 1] {
    case UInt8(ascii: "["):
      while index < bytes.endIndex {
        if (0x40...0x7E).contains(bytes[index]) { return index + 1 }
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
    if sequence.elementsEqual("\u{1B}Z".utf8) { return true }
    guard sequence.count >= 3, let last = sequence.last else { return false }
    let body = sequence.dropFirst(2)
    let first = body.first
    switch sequence[sequence.startIndex + 1] {
    case UInt8(ascii: "["):
      switch last {
      case UInt8(ascii: "c"), UInt8(ascii: "n"): return true
      case UInt8(ascii: "q"): return first == UInt8(ascii: ">")
      case UInt8(ascii: "y"): return body.dropLast().last == UInt8(ascii: "*")
      case UInt8(ascii: "u"): return first == UInt8(ascii: "?")
      case UInt8(ascii: "p"): return body.dropLast().last == UInt8(ascii: "$")
      case UInt8(ascii: "t"):
        let parameter = body.prefix { (0x30...0x39).contains($0) }
        return ["11", "13", "14", "15", "16", "18", "19", "20", "21"]
          .contains(String(decoding: parameter, as: UTF8.self))
      default: return false
      }
    case UInt8(ascii: "]"):
      let text = body.prefix { $0 != 0x07 && $0 != 0x1B }
      if text.starts(with: "22;?".utf8) { return true }
      return text.split(separator: UInt8(ascii: ";")).dropFirst().contains {
        $0.elementsEqual([0x3F])
      }
    case UInt8(ascii: "P"):
      return body.starts(with: Array("+q".utf8)) || body.starts(with: Array("$q".utf8))
    case UInt8(ascii: "_"):
      return first == UInt8(ascii: "G")
        && String(decoding: body.prefix(64), as: UTF8.self).contains("a=q")
    default:
      return false
    }
  }
}
