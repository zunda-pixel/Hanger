import Foundation

struct TerminalModes {
  private var settings: [(key: String, sequence: Data)] = []
  private var keyboardFlags: [String] = []

  var sequences: Data {
    settings.reduce(into: Data()) { $0.append($1.sequence) }
      + keyboardFlags.reduce(into: Data()) { $0.append(Data("\u{1B}[>\($1)u".utf8)) }
  }

  mutating func apply(_ sequence: ArraySlice<UInt8>) {
    let text = String(decoding: sequence.dropFirst(), as: UTF8.self)
    switch text {
    case "c", "[!p":
      self = TerminalModes()
      return
    case "=", ">":
      set("keypad", to: sequence)
      return
    default: break
    }
    guard text.first == "[", let final = text.last else { return }
    let body = text.dropFirst().dropLast()
    switch final {
    case "h", "l":
      guard body.first == "?" else { return }
      for mode in body.dropFirst().split(separator: ";") where mode != "2026" {
        set("?\(mode)", to: Data("\u{1B}[?\(mode)\(final)".utf8))
      }
    case "r":
      if body.allSatisfy({ $0.isNumber || $0 == ";" }) { set("region", to: sequence) }
    case "m":
      if body.hasPrefix(">") { set(String(body.prefix { $0 != ";" }), to: sequence) }
    case "u":
      applyKeyboard(body)
    default: break
    }
  }

  private mutating func applyKeyboard(_ body: Substring) {
    let parameters = body.dropFirst()
    switch body.first {
    case ">":
      keyboardFlags.append(parameters.isEmpty ? "0" : String(parameters))
    case "<":
      keyboardFlags.removeLast(min(Int(parameters) ?? 1, keyboardFlags.count))
    case "=":
      let values = parameters.split(separator: ";").compactMap { Int($0) }
      let current = keyboardFlags.popLast().flatMap { Int($0) } ?? 0
      let flags = values.first ?? 0
      switch values.dropFirst().first ?? 1 {
      case 2: keyboardFlags.append(String(current | flags))
      case 3: keyboardFlags.append(String(current & ~flags))
      default: keyboardFlags.append(String(flags))
      }
    default: break
    }
  }

  private mutating func set(
    _ key: String,
    to sequence: some Sequence<UInt8>
  ) {
    settings.removeAll { $0.key == key }
    settings.append((key, Data(sequence)))
  }
}
