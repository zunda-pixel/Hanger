import Foundation
import HangerCore
import Testing

@testable import HangerClient

@Suite struct LaunchAgentTests {
  @Test func describesTheDaemonToLaunchd() throws {
    let agent = LaunchAgent(
      executable: URL(filePath: "/opt/bin/hangerd"),
      paths: HangerPaths(root: URL(filePath: "/tmp/a b/", directoryHint: .isDirectory)))
    let object = try unsafe PropertyListSerialization.propertyList(from: agent.propertyList(), format: nil)
    let plist = try #require(object as? [String: Any])
    #expect(plist["Label"] as? String == LaunchAgent.label)
    #expect(plist["ProgramArguments"] as? [String] == ["/opt/bin/hangerd"])
    #expect(plist["EnvironmentVariables"] as? [String: String] == ["HANGER_HOME": "/tmp/a b/"])
    #expect(plist["StandardErrorPath"] as? String == "/tmp/a b/logs/hangerd.log")
    #expect(agent.propertyListURL.lastPathComponent == "com.github.zunda-pixel.hangerd.plist")
  }
}
