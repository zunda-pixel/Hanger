import ArgumentParser
import Darwin
import Foundation
import HangerClient
import HangerCore
import HangerLauncher

struct RunCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "run",
    abstract: "Run a build once this Mac has room for it.",
    discussion: """
      Waits while other builds keep this Mac busy, or use the same derived data. Then it becomes the \
      command, so output, signals and the exit code are the command's own.

        hanger run -- xcodebuild -scheme App build
        hanger run -- swift build
        hanger run --on "Mac Studio" -- xcodebuild -scheme App test

      With --on, the command runs on another Mac, in a copy of this repository with your \
      uncommitted changes. Its output comes back, and so does the bundle you ask xcodebuild for \
      with -resultBundlePath.

      Inside a Hanger session, xcodebuild waits by itself.
      """)

  @Option(
    help: "The Mac to run on: a paired one's name or ID, or auto for the one with the most room.")
  var on: String?

  @Argument(parsing: .postTerminator, help: "The command to run.")
  var command: [String]

  func validate() throws {
    if command.isEmpty { throw ValidationError("Say what to run: hanger run -- swift build") }
  }

  func run() async throws {
    if let on {
      let client =
        on == HostTable.automatic
        ? try await HostTable.leastBusy() : try await HostTable.client(on: on)
      if !client.isLocal { return try await run(with: client) }
    }
    try await runHere()
  }

  private func run(with client: DaemonClient) async throws {
    let directory = URL(
      filePath: FileManager.default.currentDirectoryPath, directoryHint: .isDirectory)
    let run = Task {
      try await client.run(command, inCopyOf: directory) { event in
        switch event {
        case .standardOutput(let data): try FileHandle.standardOutput.write(contentsOf: data)
        case .standardError(let data): try FileHandle.standardError.write(contentsOf: data)
        case .copy(let event): Self.report(WorkspaceTable.describe(event))
        case .waiting: Self.report("Waiting for other builds on that Mac.")
        }
      }
    }
    let interruption = Interruption { run.cancel() }
    let result = await run.result
    if let signal = interruption.signal { throw ExitCode(Interruption.exitCodeBase + signal) }
    let code = try result.get()
    if code != 0 { throw ExitCode(code) }
  }

  private func runHere() async throws {
    let environment = ProcessInfo.processInfo.environment
    let job = Self.job(
      for: command, directory: FileManager.default.currentDirectoryPath, environment: environment)
    if environment[Job.environmentVariable] == nil {
      try await DaemonClient().startJob(job) {
        Self.report(JobTable.waitingNotice)
      }
    }
    let error = ProcessImage.replace(
      with: command[0], arguments: Array(command.dropFirst()),
      environment: [Job.environmentVariable: "\(getpid())"])
    Self.report("Error: \(error)")
    throw ExitCode(error.exitCode)
  }

  private static func report(_ message: String) {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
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
