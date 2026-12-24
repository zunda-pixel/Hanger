import Foundation
import Testing

@testable import HangerCore

@Suite struct HangerPathsTests {
  @Test func homeVariableOverridesRoot() {
    let paths = HangerPaths(environment: ["HANGER_HOME": "/tmp/hanger-a"])
    #expect(paths.socket.path(percentEncoded: false) == "/tmp/hanger-a/hangerd.sock")
  }

  @Test(arguments: [[:], ["HANGER_HOME": ""]])
  func defaultsToApplicationSupport(environment: [String: String]) {
    let path = HangerPaths(environment: environment).root.path(percentEncoded: false)
    #expect(path.hasSuffix("/Library/Application Support/Hanger/"))
  }

  @Test func detectsSocketPathsThatDoNotFit() {
    // "/" + name + "/hangerd.sock" is name + 14 bytes.
    let fits = HangerPaths(root: URL(filePath: "/" + String(repeating: "a", count: 89)))
    let tooLong = HangerPaths(root: URL(filePath: "/" + String(repeating: "a", count: 90)))
    #expect(fits.isSocketPathUsable)
    #expect(!tooLong.isSocketPathUsable)
  }
}
