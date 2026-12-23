import Darwin
public import Foundation
public import HangerCore

public struct LaunchAgentError: Error, CustomStringConvertible {
  public let description: String
}

public struct LaunchAgent: Sendable {
  public static let label = "com.github.zunda-pixel.hangerd"

  private static let exitTimeout = 30

  public let executable: URL
  public let paths: HangerPaths
  public let directory: URL
  public let port: String?

  public init(
    executable: URL,
    paths: HangerPaths = HangerPaths(),
    directory: URL = URL.libraryDirectory.appending(path: "LaunchAgents"),
    port: String? = ProcessInfo.processInfo.environment[HostAddress.portVariable]
  ) {
    self.executable = executable
    self.paths = paths
    self.directory = directory
    self.port = port
  }

  public var propertyListURL: URL { directory.appending(path: "\(Self.label).plist") }

  public func propertyList() throws -> Data {
    let log = paths.logs.appending(path: "hangerd.log").path(percentEncoded: false)
    let root = paths.root.path(percentEncoded: false)
    var environment = [HangerPaths.homeVariable: root]
    environment[HostAddress.portVariable] = port
    return try PropertyListSerialization.data(
      fromPropertyList: [
        "Label": Self.label,
        "ProgramArguments": [executable.path(percentEncoded: false)],
        "EnvironmentVariables": environment,
        "RunAtLoad": true,
        "KeepAlive": ["SuccessfulExit": false],
        "ProcessType": "Interactive",
        "ExitTimeOut": Self.exitTimeout,
        "StandardOutPath": log,
        "StandardErrorPath": log,
      ] as [String: Any], format: .xml, options: 0)
  }

  public var installedPaths: HangerPaths? {
    guard let data = try? Data(contentsOf: propertyListURL),
      let object = try? unsafe PropertyListSerialization.propertyList(from: data, format: nil),
      let environment = (object as? [String: Any])?["EnvironmentVariables"] as? [String: String],
      let root = environment[HangerPaths.homeVariable]
    else { return nil }
    return HangerPaths(root: URL(filePath: root, directoryHint: .isDirectory))
  }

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

    try await unload()
    if let status = try? await DaemonClient(paths: paths).status() {
      throw LaunchAgentError(
        description:
          "Another hangerd (process \(status.processID)) is running. Stop it, then try again.")
    }
    try propertyList().write(to: propertyListURL, options: .atomic)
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
    for _ in 0..<(Self.exitTimeout + 5) * 10 {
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
