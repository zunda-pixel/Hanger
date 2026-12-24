import Foundation

public struct XcodeBuild: Sendable, Equatable {
  private static let optionsWithoutBuilding: Set = [
    "-help", "-usage", "-version", "-license", "-list", "-find-executable", "-find-library",
    "-showsdks", "-showBuildSettings", "-showBuildSettingsForIndex", "-showdestinations",
    "-showTestPlans", "-showComponent", "-checkFirstLaunchStatus", "-runFirstLaunch",
    "-downloadPlatform", "-downloadAllPlatforms", "-downloadComponent", "-importPlatform",
    "-importComponent", "-deleteComponent", "-prepareDeviceSupport",
  ]

  public let derivedData: String?

  public init?(
    command: [String],
    directory: String
  ) {
    guard let arguments = Self.arguments(in: command),
      Self.optionsWithoutBuilding.isDisjoint(with: arguments)
    else { return nil }
    let base = URL(filePath: directory, directoryHint: .isDirectory)
    func path(after option: String) -> String? {
      guard let index = arguments.lastIndex(of: option), index + 1 < arguments.count else {
        return nil
      }
      return Self.path(of: URL(filePath: arguments[index + 1], relativeTo: base))
    }
    if let named = path(after: "-derivedDataPath") {
      derivedData = named
    } else if arguments.contains("-xctestrun") {
      derivedData = nil
    } else {
      derivedData =
        path(after: "-workspace") ?? path(after: "-project")
        ?? Self.path(of: Self.project(in: base))
    }
  }

  public static func valueIndex(
    of option: String,
    in command: [String]
  ) -> Int? {
    guard let start = argumentsStart(in: command),
      let index = command[start...].lastIndex(of: option), index + 1 < command.count
    else { return nil }
    return index + 1
  }

  private static func arguments(in command: [String]) -> [String]? {
    argumentsStart(in: command).map { Array(command[$0...]) }
  }

  public static func argumentsStart(in command: [String]) -> Int? {
    guard let executable = command.first else { return nil }
    switch URL(filePath: executable).lastPathComponent {
    case "xcodebuild": return 1
    case "xcrun":
      guard let (index, tool) = XcrunArguments.launchedTool(in: Array(command.dropFirst())),
        tool == "xcodebuild"
      else { return nil }
      return index + 2
    default: return nil
    }
  }

  private static func project(in directory: URL) -> URL {
    let contents = try? FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: nil)
    for type in ["xcodeproj", "xcworkspace"] {
      let found = (contents ?? []).filter { $0.pathExtension == type }
      if !found.isEmpty { return found.count == 1 ? found[0] : directory }
    }
    return directory
  }

  private static func path(of url: URL) -> String {
    var existing = url.standardizedFileURL
    var missing: [String] = []
    while existing.pathComponents.count > 1,
      !FileManager.default.fileExists(atPath: existing.path(percentEncoded: false))
    {
      missing.insert(existing.lastPathComponent, at: 0)
      existing.deleteLastPathComponent()
    }
    let resolved = missing.reduce(existing.resolvingSymlinksInPath()) { $0.appending(path: $1) }
    let path = resolved.path(percentEncoded: false)
    return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
  }
}
