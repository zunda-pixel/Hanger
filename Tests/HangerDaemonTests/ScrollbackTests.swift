import Foundation
import Testing

@testable import HangerDaemon

@Suite struct ScrollbackTests {
  private func filter(_ text: String) -> String {
    String(decoding: Scrollback.removingQueries(from: Array(text.utf8)[...]), as: UTF8.self)
  }

  @Test(arguments: [
    "\u{1B}[c", "\u{1B}[>c", "\u{1B}[6n", "\u{1B}[?6n", "\u{1B}[>0q", "\u{1B}[?u", "\u{1B}[?2026$p",
    "\u{1B}[18t", "\u{1B}]11;?\u{07}", "\u{1B}]4;1;?\u{1B}\\", "\u{1B}P+q544e\u{1B}\\",
    "\u{1B}_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\u{1B}\\",
  ])
  func removesQueries(query: String) {
    #expect(filter("before\(query)after") == "beforeafter")
  }

  @Test(arguments: [
    "\u{1B}[31mred\u{1B}[0m", "\u{1B}[?1049h", "\u{1B}[>1u", "\u{1B}[<u", "\u{1B}[2 q", "\u{1B}[22;0t",
    "\u{1B}]0;what?\u{07}", "\u{1B}]8;;https://example.com/?a=1\u{1B}\\link", "\u{1B}7\u{1B}8",
    "日本語\r\n", "\u{1B}", "\u{1B}[", "\u{1B}]0;unfinished",
  ])
  func keepsEverythingElse(text: String) {
    #expect(filter(text) == text)
  }

  @Test func keepsRecentOutputFromASafePoint() {
    var scrollback = Scrollback(capacity: 100)
    for number in 0..<100 { scrollback.append(Data("\u{1B}[3\(number % 8)mline \(number)\n".utf8)) }
    let replay = scrollback.replay
    #expect(replay.count <= 125)
    #expect(replay.first == 0x0A || replay.first == 0x1B)
    #expect(replay.suffix(8) == Data("line 99\n".utf8))
  }
}
