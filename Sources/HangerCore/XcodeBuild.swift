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
    arguments: [String],
    directory: String
  ) {
    guard Self.optionsWithoutBuilding.isDisjoint(with: arguments) else { return nil }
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

  private static func project(in directory: URL) -> URL {
    let contents = try? FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: nil)
    let projects = (contents ?? []).filter { $0.pathExtension == "xcodeproj" }
    return projects.count == 1 ? projects[0] : directory
  }

  private static func path(of url: URL) -> String {
    let path = url.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
    return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
  }
}
