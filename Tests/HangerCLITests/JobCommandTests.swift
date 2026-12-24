import ArgumentParser
import Darwin
import Foundation
import HangerCore
import Testing

@testable import hanger

@Suite struct JobCommandTests {
  @Test func passesTheCommandOnUntouched() throws {
    let run = try #require(
      try HangerCommand.parseAsRoot(["run", "--", "swift", "build", "-c", "release", "--help"])
        as? RunCommand)
    #expect(run.command == ["swift", "build", "-c", "release", "--help"])
  }

  @Test func runsOnAnotherMac() throws {
    let run = try #require(
      try HangerCommand.parseAsRoot(["run", "--on", "Studio", "--", "swift", "test", "--on", "x"])
        as? RunCommand)
    #expect(run.on == "Studio")
    #expect(run.command == ["swift", "test", "--on", "x"])
  }

  @Test func anInterruptionEndsEvenACommandThatCannotStop() async {
    // Such as one that writes to a pipe nobody reads.
    await #expect(processExitsWith: .exitCode(130)) {
      let interruption = Interruption {}
      kill(getpid(), SIGINT)
      sleep(20)
      withExtendedLifetime(interruption) {}
    }
  }

  @Test func needsACommand() {
    #expect(throws: (any Error).self) { try HangerCommand.parseAsRoot(["run", "--"]) }
    #expect(throws: (any Error).self) { try HangerCommand.parseAsRoot(["run"]) }
    #expect(throws: (any Error).self) { try HangerCommand.parseAsRoot(["run", "swift"]) }
  }

  @Test func describesTheJob() {
    let session = UUID()
    let job = RunCommand.job(
      for: ["/usr/bin/xcodebuild", "-project", "A.xcodeproj"], directory: "/src",
      environment: ["HANGER_SESSION_ID": session.uuidString])
    #expect(job.tool == "xcodebuild")
    #expect(job.derivedData == "/src/A.xcodeproj")
    #expect(job.sessionID == session)
    #expect(
      RunCommand.job(for: ["swift", "build"], directory: "/src", environment: [:]).derivedData
        == nil)
  }

  @Test func listsJobs() {
    let session = UUID(uuidString: "1A2B3C4D-0000-0000-0000-000000000000")
    let table = JobTable.render(
      JobOverview(
        running: [Job(processID: 12, tool: "xcodebuild", directory: "/a", sessionID: session)],
        waiting: [Job(processID: 345, tool: "swift", directory: "/b")]))
    #expect(
      table == """
        PROCESS  STATE    TOOL        SESSION   DIRECTORY
        12       running  xcodebuild  1a2b3c4d  /a
        345      waiting  swift       -         /b
        """)
    #expect(JobTable.render(JobOverview(running: [], waiting: [])) == "No builds.")
  }
}
