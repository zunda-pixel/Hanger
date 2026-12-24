import Foundation
import Testing

@testable import HangerDaemon

@Suite struct ScrollbackTests {
  private func filter(_ text: String) -> String {
    String(decoding: Scrollback.removingSideEffects(from: Array(text.utf8)[...]), as: UTF8.self)
  }

  @Test(arguments: [
    "\u{1B}[c", "\u{1B}[>c", "\u{1B}[6n", "\u{1B}[?6n", "\u{1B}[>0q", "\u{1B}[?u", "\u{1B}[?2026$p",
    "\u{1B}[18t", "\u{1B}]11;?\u{07}", "\u{1B}]4;1;?\u{1B}\\", "\u{1B}P+q544e\u{1B}\\",
    "\u{1B}_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\u{1B}\\",
    "\u{1B}Z", "\u{1B}[1;1;1;1;2;2*y", "\u{1B}]22;?__current__\u{1B}\\",
    "\u{1B}]5522;type=read;\u{1B}\\",
  ])
  func removesQueries(query: String) {
    #expect(filter("before\(query)after") == "beforeafter")
  }

  @Test(arguments: [
    "\u{1B}]52;c;aGk=\u{07}", "\u{1B}]9;hello\u{1B}\\", "\u{1B}]777;notify;a;b\u{07}", "\u{07}",
  ])
  func removesNotificationsAndClipboardWrites(sequence: String) {
    #expect(filter("before\(sequence)after") == "beforeafter")
  }

  @Test func setsModesThatReportOnlyOnce() {
    let on = "\u{1B}[?1004h"
    let off = "\u{1B}[?1004l"
    #expect(filter("a\(on)b\(off)c") == "ab\(off)c")
    #expect(filter("a\(on)b\(off)c\(on)d") == "abc\(on)d")
    #expect(filter("a\u{1B}[?1000;1004h\(on)") == "a\u{1B}[?1000h\(on)")
    #expect(filter("\(on)\u{1B}cb") == "\u{1B}cb")

    var scrollback = Scrollback(capacity: 10)
    scrollback.append(Data("\(on)0123456789\n".utf8))
    scrollback.append(Data("0123456789\(off)".utf8))
    #expect(!String(decoding: scrollback.replay, as: UTF8.self).contains(on))
  }

  @Test func silencesGraphics() {
    #expect(
      filter("\u{1B}_Ga=T,q=1,i=1;AAAA\u{1B}\\") == "\u{1B}_Ga=T,i=1,q=2;AAAA\u{1B}\\")
    #expect(filter("\u{1B}_Ga=d\u{1B}\\") == "\u{1B}_Ga=d,q=2\u{1B}\\")
    #expect(filter("\u{1B}_Ga=T;AA") == "\u{1B}_Ga=T;AA")
  }

  @Test func keepsModesSetInDiscardedOutput() {
    var scrollback = Scrollback(capacity: 100)
    scrollback.append(
      Data(
        "\u{1B}[?2004h\u{1B}[?1000;1006h\u{1B}[?1000l\u{1B}[>1u\u{1B}[>5u\u{1B}[<u\u{1B}[>4;2m".utf8
      ))
    for number in 0..<100 { scrollback.append(Data("line \(number)\n".utf8)) }
    let replay = String(decoding: scrollback.replay, as: UTF8.self)
    #expect(
      replay.hasPrefix("\u{1B}[?2004h\u{1B}[?1006h\u{1B}[?1000l\u{1B}[>4;2m\u{1B}[>1u\nline "),
      "\(replay)")
  }

  @Test func aResetForgetsEarlierModes() {
    var scrollback = Scrollback(capacity: 10)
    scrollback.append(Data("\u{1B}[?2004h\u{1B}[>1u\u{1B}c\u{1B}[?25l\n".utf8))
    scrollback.append(Data("0123456789".utf8))
    #expect(String(decoding: scrollback.replay, as: UTF8.self).hasPrefix("\u{1B}[?25l0123"))
  }

  @Test(arguments: [
    "\u{1B}[31mred\u{1B}[0m", "\u{1B}[?1049h", "\u{1B}[>1u", "\u{1B}[<u", "\u{1B}[2 q",
    "\u{1B}[22;0t",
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
