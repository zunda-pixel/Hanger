import Darwin
import Foundation
import HangerClient
import HangerCore

@main
struct ShimCommand {
  static func main() async {
    let arguments = CommandLine.arguments
    let name = arguments.first.map { URL(filePath: $0).lastPathComponent } ?? ""
    guard let tool = ShimmedTool(rawValue: name) else {
      fail("hanger-shim stands in for xcrun and xcodebuild inside a Hanger session.")
    }
    var passed = Array(arguments.dropFirst())
    let session = ProcessInfo.processInfo.environment["HANGER_SESSION_ID"].flatMap(UUID.init)
    if let session, tool.needsCheck(passed) {
      do {
        let overview = try await DaemonClient().simulators()
        passed = try tool.check(passed, against: SessionSimulators(overview, session: session))
      } catch {
        fail("\(error)")
      }
    }
    let isQueued = await wait(for: tool, passed, in: session)
    let error = ProcessImage.replace(
      with: tool.path, arguments: passed,
      environment: isQueued ? [Job.environmentVariable: "\(getpid())"] : [:])
    fail("\(error)")
  }

  private static func wait(
    for tool: ShimmedTool,
    _ arguments: [String],
    in session: UUID?
  ) async -> Bool {
    let directory = FileManager.default.currentDirectoryPath
    guard let session, ProcessInfo.processInfo.environment[Job.environmentVariable] == nil,
      let build = XcodeBuild(command: [tool.rawValue] + arguments, directory: directory)
    else { return false }
    let job = Job(
      processID: getpid(), tool: "xcodebuild", directory: directory,
      derivedData: build.derivedData, sessionID: session)
    do {
      try await DaemonClient().startJob(job) {
        report("Waiting for other builds. `hanger job list` shows them.")
      }
      return true
    } catch {
      report("Building without waiting for other builds. \(error)")
      return false
    }
  }

  private static func report(_ message: String) {
    FileHandle.standardError.write(Data("hanger: \(message)\n".utf8))
  }

  private static func fail(_ message: String) -> Never {
    report(message)
    exit(64)
  }
}
