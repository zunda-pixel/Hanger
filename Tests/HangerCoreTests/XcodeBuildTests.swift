import Foundation
import HangerCore
import Testing

@Suite struct XcodeBuildTests {
  private func derivedData(
    _ command: String,
    in directory: String = "/src/app"
  ) throws -> String? {
    try #require(
      XcodeBuild(
        command: ["xcodebuild"] + command.split(separator: " ").map(String.init),
        directory: directory)
    ).derivedData
  }

  @Test(arguments: [
    "-version", "-list -project App.xcodeproj", "-showBuildSettings -scheme App",
    "-downloadPlatform iOS", "-showdestinations -scheme App",
  ])
  func doesNotCountWhatDoesNotBuild(command: String) {
    #expect(
      XcodeBuild(
        command: ["xcodebuild"] + command.split(separator: " ").map(String.init), directory: "/")
        == nil)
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

  @Test(arguments: [("xcodeproj", "-project"), ("xcworkspace", "-workspace")])
  func findsTheProjectLikeXcodebuildDoes(
    type: String,
    option: String
  ) throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let project = root.appending(path: "App.\(type)")
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = root.path(percentEncoded: false)
    #expect(
      try derivedData("build -scheme App", in: directory)
        == derivedData("build \(option) App.\(type)", in: directory))
  }

  @Test func aLinkLeadsToTheSamePlaceBeforeAndAfterTheFirstBuild() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let real = root.appending(path: "real")
    let link = root.appending(path: "link")
    try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
    let directory = link.path(percentEncoded: false)
    let before = try derivedData("build -derivedDataPath a/b", in: directory)
    try FileManager.default.createDirectory(
      at: real.appending(path: "a/b"), withIntermediateDirectories: true)
    #expect(try derivedData("build -derivedDataPath a/b", in: directory) == before)
    #expect(before?.hasSuffix("/real/a/b") == true)
  }

  @Test func looksThroughXcrun() {
    func path(_ command: [String]) -> String?? {
      XcodeBuild(command: command, directory: "/src").map(\.derivedData)
    }
    #expect(
      path(["/usr/bin/xcrun", "--sdk", "macosx", "xcodebuild", "-project", "A.xcodeproj"])
        == "/src/A.xcodeproj")
    #expect(path(["xcrun", "swift", "build"]) == .none)
    #expect(path(["xcrun", "--find", "xcodebuild"]) == .none)
    #expect(path(["make"]) == .none)
    #expect(path([]) == .none)
  }
}
