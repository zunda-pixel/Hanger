import Darwin
import Foundation
import HangerCore

public struct LaunchAgentError: Error, CustomStringConvertible {
  public let description: String
}

/// Registers `hangerd` with launchd, so that it starts at login and restarts after a crash.
public struct LaunchAgent: Sendable {
  public static let label = "com.github.zunda-pixel.hangerd"

  public let executable: URL
  public let paths: HangerPaths
  public let directory: URL

  public init(
    executable: URL,
    paths: HangerPaths = HangerPaths(),
    directory: URL = URL.libraryDirectory.appending(path: "LaunchAgents")
  ) {
    self.executable = executable
    self.paths = paths
    self.directory = directory
  }

  public var propertyListURL: URL { directory.appending(path: "\(Self.label).plist") }

  public func propertyList() throws -> Data {
    let log = paths.logs.appending(path: "hangerd.log").path(percentEncoded: false)
    let root = paths.root.path(percentEncoded: false)
    return try PropertyListSerialization.data(
      fromPropertyList: [
        "Label": Self.label,
        "ProgramArguments": [executable.path(percentEncoded: false)],
        "EnvironmentVariables": [HangerPaths.homeVariable: root],
        "RunAtLoad": true,
        "KeepAlive": ["SuccessfulExit": false],
        // Without this, launchd throttles the CPU and disk use of every agent under the daemon.
        "ProcessType": "Interactive",
        "StandardOutPath": log,
        "StandardErrorPath": log,
      ] as [String: Any], format: .xml, options: 0)
  }

  /// Replaces a running daemon, which ends its sessions.
  public func install() async throws {
    let path = executable.path(percentEncoded: false)
    guard FileManager.default.isExecutableFile(atPath: path) else {
      throw LaunchAgentError(description: "There is no hangerd at \(path).")
    }
    for directory in [paths.root, paths.logs] {
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try propertyList().write(to: propertyListURL, options: .atomic)

    try await unload()
    let plist = propertyListURL.path(percentEncoded: false)
    let result = try await launchctl("bootstrap", Self.domain, plist)
    guard result.status == 0 else {
      throw LaunchAgentError(description: "launchctl could not start hangerd: \(result.output)")
    }
  }

  public func uninstall() async throws {
    try await unload()
    let path = propertyListURL.path(percentEncoded: false)
    if FileManager.default.fileExists(atPath: path) {
      try FileManager.default.removeItem(at: propertyListURL)
    }
  }

  private static var domain: String { "gui/\(getuid())" }
  private static var service: String { "\(domain)/\(label)" }

  private func unload() async throws {
    guard try await launchctl("print", Self.service).status == 0 else { return }
    _ = try await launchctl("bootout", Self.service)
    // bootout can return before the daemon has ended its sessions, and bootstrap fails until then.
    for _ in 0..<100 {
      if try await launchctl("print", Self.service).status != 0 { return }
      try await Task.sleep(for: .milliseconds(100))
    }
    throw LaunchAgentError(description: "launchctl could not stop the running hangerd.")
  }

  private func launchctl(_ arguments: String...) async throws -> (status: Int32, output: String) {
    let process = Process()
    process.executableURL = URL(filePath: "/bin/launchctl")
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
    process.waitUntilExit()
    let output = String(decoding: data, as: UTF8.self)
    return (process.terminationStatus, output.trimmingCharacters(in: .whitespacesAndNewlines))
  }
}
