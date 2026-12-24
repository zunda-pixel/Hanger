import Foundation
import HangerCore
import Testing

@testable import HangerClient

@Suite struct LaunchAgentTests {
  @Test func describesTheDaemonToLaunchd() throws {
    let agent = LaunchAgent(
      executable: URL(filePath: "/opt/bin/hangerd"),
      paths: HangerPaths(root: URL(filePath: "/tmp/a b/", directoryHint: .isDirectory)),
      port: "9000")
    let object = try unsafe PropertyListSerialization.propertyList(from: agent.propertyList(), format: nil)
    let plist = try #require(object as? [String: Any])
    #expect(plist["Label"] as? String == LaunchAgent.label)
    #expect(plist["ProgramArguments"] as? [String] == ["/opt/bin/hangerd"])
    #expect(plist["EnvironmentVariables"] as? [String: String] 
        == ["HANGER_HOME": "/tmp/a b/", "HANGER_PORT": "9000"])
    #expect(plist["StandardErrorPath"] as? String == "/tmp/a b/logs/hangerd.log")
    #expect(plist["ExitTimeOut"] as? Int == 30)
    #expect(agent.propertyListURL.lastPathComponent == "com.github.zunda-pixel.hangerd.plist")
  }

  @Test func readsWhichHomeIsInstalled() throws {
    let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let agent = LaunchAgent(
      executable: URL(filePath: "/opt/bin/hangerd"),
      paths: HangerPaths(root: URL(filePath: "/tmp/other/", directoryHint: .isDirectory)),
      directory: directory)
    #expect(agent.installedPaths == nil)
    try agent.propertyList().write(to: agent.propertyListURL)
    #expect(agent.installedPaths?.socket == agent.paths.socket)
  }
}
