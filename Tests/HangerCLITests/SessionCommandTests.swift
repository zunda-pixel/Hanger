import ArgumentParser
import Testing

@testable import hanger

@Suite struct SessionCommandTests {
  private let new = ["--agent", "claude", "--detach", "--on", "auto"]

  @Test(arguments: [["--workspace", "ab"], ["--no-copy", "--continue"], ["--resume", "x"]])
  func choosesAMacOnlyForNewWork(_ options: [String]) throws {
    _ = try SessionCommand.New.parse(new)
    _ = try SessionCommand.New.parse(new + ["--branch", "mine"])
    #expect(throws: (any Error).self) { try SessionCommand.New.parse(new + options) }
  }
}
