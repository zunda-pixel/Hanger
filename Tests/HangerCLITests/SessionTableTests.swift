import Foundation
import HangerCore
import Testing

@testable import hanger

@Suite struct SessionTableTests {
  private let sessions = ["AAAA1111", "AAAA2222"].map {
    Session(
      id: UUID(uuidString: "\($0)-0000-0000-0000-000000000000")!, agent: .claude,
      workingDirectory: "/tmp/repo", createdAt: Date(timeIntervalSince1970: 0),
      state: .exited(code: 1))
  }

  @Test func findsByPrefix() throws {
    #expect(try SessionTable.find("aaaa2", in: sessions) == sessions[1])
    #expect(throws: (any Error).self) { try SessionTable.find("aaaa", in: sessions) }
    #expect(throws: (any Error).self) { try SessionTable.find("b", in: sessions) }
    #expect(throws: (any Error).self) { try SessionTable.find("", in: sessions) }
  }

  @Test func showsWhereSessionsRunOnceMacsArePaired() {
    let host = PairedHost(id: "a", name: "Mac Studio", address: HostAddress(name: "studio"))
    let lines = SessionTable.render([
      HostSessions(host: nil, sessions: [sessions[0]]),
      HostSessions(host: host, sessions: [sessions[1]]),
    ]).split(separator: "\n")
    #expect(lines[0] == "ID        AGENT   STATE       HOST        STARTED              DIRECTORY")
    #expect(lines[1] == "aaaa1111  claude  exited (1)  this Mac    1970-01-01 00:00:00  /tmp/repo")
    #expect(lines[2] == "aaaa2222  claude  exited (1)  Mac Studio  1970-01-01 00:00:00  /tmp/repo")
  }

  @Test func alignsColumns() {
    let lines = SessionTable.render([HostSessions(host: nil, sessions: sessions)]).split(separator: "\n")
    #expect(lines.count == 3)
    #expect(lines[1] == "aaaa1111  claude  exited (1)  1970-01-01 00:00:00  /tmp/repo")
    #expect(lines[0] == "ID        AGENT   STATE       STARTED              DIRECTORY")
  }
}
