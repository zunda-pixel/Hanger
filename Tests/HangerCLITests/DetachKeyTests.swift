import Foundation
import Testing

@testable import hanger

@Suite struct DetachKeyTests {
  @Test(arguments: ["\u{1D}", "\u{1B}[93;5u", "\u{1B}[93;5:1u", "\u{1B}[27;5;93~", "\u{1B}[93;69u",
    "\u{1B}[93;133u", "\u{1B}[93:125;197:1u",
  ])
  func findsEveryEncoding(key: String) {
    #expect(DetachKey.inputBeforeDetach(in: Data("ab\(key)cd".utf8)) == Data("ab".utf8))
    #expect(DetachKey.inputBeforeDetach(in: Data(key.utf8)) == Data())
  }

  @Test(arguments: ["", "]", "hello", "\u{1B}[A", "\u{1B}[93;1u", "\u{1B}[93;5:3u", "\u{1B}[93;6u", "\u{1B}[93;",
    "日本語"])
  func ignoresOtherInput(text: String) {
    #expect(DetachKey.inputBeforeDetach(in: Data(text.utf8)) == nil)
  }
}
