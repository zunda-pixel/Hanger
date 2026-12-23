import Foundation

enum DetachKey {
  static let name = "Control-]"

  private static let encodings = [
    Data([0x1D]),
    Data("\u{1B}[93;5u".utf8),
    Data("\u{1B}[93;5:1u".utf8),
    Data("\u{1B}[27;5;93~".utf8),
  ]

  static func inputBeforeDetach(in input: Data) -> Data? {
    encodings.compactMap { input.firstRange(of: $0)?.lowerBound }.min()
      .map { Data(input[input.startIndex..<$0]) }
  }
}
