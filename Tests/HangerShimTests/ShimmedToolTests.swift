import Foundation
import HangerCore
import Testing

@testable import hanger_shim

@Suite struct ShimmedToolTests {
  private static let phone = SimulatorDevice(
    id: "AAAA", name: "iPhone 18 Pro 1", type: "iPhone 18 Pro", runtime: "iOS 27.3", isBooted: true)
  private static let pad = SimulatorDevice(
    id: "BBBB", name: "iPad Pro", type: "iPad Pro", runtime: "iOS 27.3", isBooted: false)

  private func run(
    _ command: String,
    holding held: SimulatorDevice? = phone
  ) throws -> String {
    // "_" stands for a space inside an argument.
    let words = command.split(separator: " ").map { String($0.replacing("_", with: " ")) }
    let tool = try #require(ShimmedTool(rawValue: words[0]))
    let arguments = Array(words.dropFirst())
    guard tool.needsCheck(arguments) else { return "unchecked" }
    let session = UUID()
    let overview = SimulatorOverview(
      simulators: [Self.phone, Self.pad].map {
        SimulatorStatus(device: $0, availability: $0 == held ? .lent(to: .session(session)) : .free)
      }, waiting: [])
    let checked = try tool.check(
      arguments, against: SessionSimulators(overview, session: session))
    return checked.map { $0.replacing(" ", with: "_") }.joined(separator: " ")
  }

  @Test(arguments: [
    "xcrun simctl list -j", "xcrun simctl help create", "xcrun simctl", "xcrun --find simctl",
    "xcrun --sdk iphonesimulator --show-sdk-path", "xcrun swift create", "xcodebuild -version",
    "xcodebuild -scheme App -destination platform=iOS_Simulator,name=Other build",
  ])
  func leavesHarmlessCommandsAlone(command: String) throws {
    #expect(try run(command, holding: nil) == "unchecked")
  }

  @Test(arguments: [
    "xcrun simctl create New iPhone_18_Pro", "xcrun simctl clone AAAA Copy",
    "xcrun -sdk iphonesimulator simctl create New X", "xcrun simctl --set /tmp/x create New X",
    "xcrun simctl delete AAAA", "xcrun simctl shutdown all", "xcrun simctl erase AAAA all",
    "xcrun simctl boot BBBB", "xcrun simctl erase AAAA BBBB", "xcrun simctl launch --console BBBB app",
    "xcodebuild test -destination platform=iOS_Simulator,name=iPad_Pro",
    "xcodebuild test -destination id=BBBB",
    "xcrun xcodebuild test -destination platform=iOS_Simulator,id=BBBB",
  ])
  func refusesOtherSimulators(command: String) {
    #expect(throws: ShimRefusal.self) { try run(command) }
  }

  @Test(arguments: [
    "xcrun simctl boot AAAA", "xcrun simctl install booted My.app",
    "xcodebuild test -destination platform=iOS_Simulator,name=iPhone_18_Pro",
  ])
  func asksToBorrowFirst(command: String) {
    #expect(throws: ShimRefusal.self) { try run(command, holding: nil) }
  }

  @Test(arguments: [
    ("xcrun simctl install booted My.app", "simctl install AAAA My.app"),
    ("xcrun simctl launch --console booted com.example booted", "simctl launch --console AAAA com.example booted"),
    ("xcrun simctl spawn -a arm64 iPhone_18_Pro log", "simctl spawn -a arm64 AAAA log"),
    ("xcrun simctl pbsync host booted", "simctl pbsync host AAAA"),
    ("xcodebuild test -destination platform=macOS", "test -destination platform=macOS"),
    (
      "xcodebuild -parallel-testing-enabled YES -destination platform=iOS_Simulator,name=iPhone_18_Pro,OS=latest test",
      "-destination platform=iOS_Simulator,id=AAAA test -parallel-testing-enabled NO"
    ),
    (
      "xcodebuild test -destination platform=iOS_Simulator",
      "test -destination platform=iOS_Simulator,id=AAAA -parallel-testing-enabled NO"
    ),
  ])
  func pointsCommandsAtTheHeldSimulator(
    command: String,
    expected: String
  ) throws {
    #expect(try run(command) == expected)
  }
}
