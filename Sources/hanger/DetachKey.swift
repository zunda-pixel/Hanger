import Foundation

/// Control-], which leaves a session running in the background.
enum DetachKey {
  static let name = "Control-]"

  /// Agents can switch the terminal to other keyboard encodings, so the key arrives in several forms.
  private static let encodings = [
    Data([0x1D]),
    // Kitty keyboard protocol, without and with an explicit press event.
    Data("\u{1B}[93;5u".utf8),
    Data("\u{1B}[93;5:1u".utf8),
    // xterm modifyOtherKeys.
    Data("\u{1B}[27;5;93~".utf8),
  ]

  /// Returns the input typed before the key, or `nil` if the key is not in `input`.
  static func inputBeforeDetach(in input: Data) -> Data? {
    encodings.compactMap { input.firstRange(of: $0)?.lowerBound }.min()
      .map { Data(input[input.startIndex..<$0]) }
  }
}
