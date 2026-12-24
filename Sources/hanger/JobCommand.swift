import ArgumentParser
import Darwin
import Foundation
import HangerClient
import HangerCore

struct RunCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "run",
    abstract: "Run a build once this Mac has room for it.",
    discussion: """
      Waits while other builds keep this Mac busy, or use the same derived data. Then it becomes the \
      command, so output, signals and the exit code are the command's own.

        hanger run -- xcodebuild -scheme App build
        hanger run -- swift build

      Inside a Hanger session, xcodebuild waits by itself.
      """)

  @Argument(parsing: .postTerminator, help: "The command to run.")
  var command: [String]

  func validate() throws {
    if command.isEmpty { throw ValidationError("Say what to run: hanger run -- swift build") }
  }

  func run() async throws {
    let environment = ProcessInfo.processInfo.environment
    let job = Self.job(
      for: command, directory: FileManager.default.currentDirectoryPath, environment: environment)
    if environment[Job.environmentVariable] == nil {
      try await DaemonClient().startJob(job) {
        FileHandle.standardError.write(Data("\(JobTable.waitingNotice)\n".utf8))
      }
    }
    let error = ProcessImage.replace(
      with: command[0], arguments: Array(command.dropFirst()),
      environment: [Job.environmentVariable: "\(getpid())"])
    FileHandle.standardError.write(Data("Error: \(error)\n".utf8))
    throw ExitCode(error.exitCode)
  }

  static func job(
    for words: [String],
    directory: String,
    environment: [String: String]
  ) -> Job {
    let build = XcodeBuild(command: words, directory: directory)
    return Job(
      processID: getpid(), tool: URL(filePath: words[0]).lastPathComponent, directory: directory,
      derivedData: build?.derivedData,
      sessionID: environment["HANGER_SESSION_ID"].flatMap(UUID.init(uuidString:)))
  }
}

struct JobCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "job",
    abstract: "See the builds on this Mac.",
    subcommands: [List.self]
  )

  struct List: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "List the builds that run, and those that wait for room.")

    func run() async throws {
      print(JobTable.render(try await DaemonClient().jobs()))
    }
  }
}

enum JobTable {
  static let waitingNotice = "Waiting for other builds. `hanger job list` shows them."

  static func render(_ overview: JobOverview) -> String {
    guard !(overview.running + overview.waiting).isEmpty else { return "No builds." }
    func rows(
      _ jobs: [Job],
      _ state: String
    ) -> [[String]] {
      jobs.map { job in
        [
          "\(job.processID)", state, job.tool,
          job.sessionID.map { $0.uuidString.prefix(8).lowercased() } ?? "-", job.directory,
        ]
      }
    }
    return Columns.align(
      [["PROCESS", "STATE", "TOOL", "SESSION", "DIRECTORY"]]
        + rows(overview.running, "running") + rows(overview.waiting, "waiting"))
  }
}
