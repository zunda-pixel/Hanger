import Foundation
import HangerCore
import Testing

@Suite struct XcodeBuildTests {
  private func derivedData(
    _ command: String,
    in directory: String = "/src/app"
  ) throws -> String? {
    try #require(
      XcodeBuild(arguments: command.split(separator: " ").map(String.init), directory: directory)
    ).derivedData
  }

  @Test(arguments: [
    "-version", "-list -project App.xcodeproj", "-showBuildSettings -scheme App",
    "-downloadPlatform iOS", "-showdestinations -scheme App",
  ])
  func doesNotCountWhatDoesNotBuild(command: String) {
    #expect(
      XcodeBuild(arguments: command.split(separator: " ").map(String.init), directory: "/") == nil)
  }

  @Test func tellsWhichBuildsShareDerivedData() throws {
    #expect(try derivedData("build -derivedDataPath ../out/") == "/src/out")
    #expect(try derivedData("build -project App.xcodeproj -derivedDataPath /out") == "/out")
    #expect(try derivedData("build -project ./App.xcodeproj") == "/src/app/App.xcodeproj")
    #expect(
      try derivedData("test -project App.xcodeproj -scheme A")
        == derivedData("build -project ../app/App.xcodeproj -scheme B", in: "/src/other"))
    #expect(try derivedData("build -workspace App.xcworkspace") == "/src/app/App.xcworkspace")
    // Without a project of its own there, this is a Swift package.
    #expect(try derivedData("build -scheme App") == "/src/app")
    #expect(try derivedData("test-without-building -xctestrun a.xctestrun") == nil)
  }

  @Test func findsTheProjectLikeXcodebuildDoes() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let project = root.appending(path: "App.xcodeproj")
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = root.path(percentEncoded: false)
    #expect(
      try derivedData("build -scheme App", in: directory)
        == derivedData("build -project App.xcodeproj", in: directory))
  }
}
