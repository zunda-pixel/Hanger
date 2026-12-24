import Foundation
import HangerCore

struct ShimRefusal: Error, Equatable, CustomStringConvertible {
  let description: String

  static func creating(_ subcommand: String) -> Self {
    Self(
      description: """
        `simctl \(subcommand)` is not available in a Hanger session, because simulators are shared \
        and reused. Borrow an existing one with `hanger sim take --device <type>`.
        """)
  }

  static let everyDevice = Self(
    description: "This would affect simulators that other sessions use. Name your own instead.")

  static let noDestination = Self(
    description: """
      Say where to test, because Xcode might pick another session's simulator. Add \
      -destination 'platform=iOS Simulator' for the one this session holds, or for example \
      -destination 'platform=macOS'.
      """)

  static func wrongSystem(
    _ system: String,
    held: SimulatorDevice
  ) -> Self {
    Self(
      description: """
        This session holds \(held.name) with \(held.runtime), not \(system). Leave OS out to use it, \
        or run `hanger sim release` and take one with that version.
        """)
  }

  static func notHeld(
    _ device: String?,
    held: SimulatorDevice?
  ) -> Self {
    let request = device.map { " --device '\($0)'" } ?? ""
    guard let held else {
      return Self(
        description: """
          This session holds no simulator. Borrow one with `hanger sim take\(request)`, which \
          prints its UDID.
          """)
    }
    return Self(
      description: """
        This session holds \(held.name) (\(held.id)), not \(device ?? "that one"). Use it, or \
        switch with `hanger sim release` and `hanger sim take\(request)`.
        """)
  }
}

struct SessionSimulators {
  let all: [SimulatorDevice]
  let held: SimulatorDevice?

  init(
    _ overview: SimulatorOverview,
    session: UUID
  ) {
    all = overview.simulators.map(\.device)
    held =
      overview.simulators
      .first { $0.availability == .lent(to: .session(session)) }?.device
  }

  func resolve(
    _ device: String?,
    system: String? = nil
  ) throws -> String {
    guard let held, held.matches(device) else { throw ShimRefusal.notHeld(device, held: held) }
    if let system, system.lowercased() != "latest" {
      let version = held.runtime.split(separator: " ").last ?? ""
      guard version == system || version.hasPrefix("\(system).") else {
        throw ShimRefusal.wrongSystem(system, held: held)
      }
    }
    return held.id
  }
}

enum ShimmedTool: String {
  case xcrun
  case xcodebuild

  var path: String { "/usr/bin/\(rawValue)" }

  func needsCheck(_ arguments: [String]) -> Bool {
    switch self {
    case .xcodebuild:
      XcodebuildArguments.runsTests(arguments)
    case .xcrun:
      switch Self.launchedTool(in: arguments) {
      case .some((let index, "simctl")):
        SimctlArguments.needsCheck(Array(arguments[(index + 1)...]))
      case .some((let index, "xcodebuild")):
        XcodebuildArguments.runsTests(Array(arguments[(index + 1)...]))
      default: false
      }
    }
  }

  func build(
    _ arguments: [String],
    directory: String
  ) -> XcodeBuild? {
    switch self {
    case .xcodebuild:
      return XcodeBuild(arguments: arguments, directory: directory)
    case .xcrun:
      guard let (index, name) = Self.launchedTool(in: arguments), name == "xcodebuild" else {
        return nil
      }
      return XcodeBuild(arguments: Array(arguments[(index + 1)...]), directory: directory)
    }
  }

  func check(
    _ arguments: [String],
    against simulators: SessionSimulators
  ) throws -> [String] {
    switch self {
    case .xcodebuild:
      return try XcodebuildArguments.check(arguments, against: simulators)
    case .xcrun:
      guard let (index, tool) = Self.launchedTool(in: arguments) else { return arguments }
      let rest = Array(arguments[(index + 1)...])
      let checked =
        tool == "simctl"
        ? try SimctlArguments.check(rest, against: simulators)
        : try XcodebuildArguments.check(rest, against: simulators)
      return Array(arguments[...index]) + checked
    }
  }

  static func launchedTool(in arguments: [String]) -> (index: Int, name: String)? {
    var index = 0
    while index < arguments.count {
      let argument = arguments[index]
      guard argument.hasPrefix("-") else {
        return (index, URL(filePath: argument).lastPathComponent)
      }
      switch argument.drop(while: { $0 == "-" }) {
      case "f", "find": return nil
      case "sdk", "toolchain": index += 2
      default: index += 1
      }
    }
    return nil
  }
}
