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
    var argv = unsafe ([tool.path] + passed).map { unsafe strdup($0) } + [nil]
    unsafe execv(tool.path, &argv)
    fail("Cannot run \(tool.path): \(unsafe String(cString: strerror(errno)))")
  }

  private static func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("hanger: \(message)\n".utf8))
    exit(64)
  }
}
