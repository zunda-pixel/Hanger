import Foundation
import HangerCore
import Subprocess
import Synchronization
import System

protocol SimulatorControl: Sendable {
  func devices() async throws -> [SimulatorDevice]
  func boot(_ id: String) async throws
  func shutDown(_ id: String) async throws
  func screenshot(
    _ request: ScreenshotRequest,
    to file: URL
  ) async throws
  func log(
    _ request: LogRequest,
    onData: @escaping @Sendable (Data) async throws -> Void
  ) async throws
}

struct SimctlError: Error, CustomStringConvertible {
  let description: String
}

extension SimctlError {
  fileprivate init(
    command: String,
    message: String
  ) {
    let message = message.trimmingCharacters(in: .whitespacesAndNewlines)
    self.init(description: "simctl \(command) failed: \(message)")
  }
}

extension LogRequest {
  var command: [String] {
    let kind =
      if let past {
        ["show", "--last", past] + (level == .default ? [] : ["--info"])
          + (level == .debug ? ["--debug"] : [])
      } else {
        ["stream", "--level", level.rawValue]
      }
    return ["log"] + kind + ["--style", "compact"] + (predicate.map { ["--predicate", $0] } ?? [])
  }
}

struct SimctlControl: SimulatorControl {
  private static let messageLimit = 1024 * 1024
  private static let stopGracePeriod = Duration.seconds(2)

  func devices() async throws -> [SimulatorDevice] {
    try SimctlList.devices(from: Data(try await simctl("list", "-j").utf8))
  }

  func boot(_ id: String) async throws {
    _ = try await simctl("bootstatus", id, "-b")
  }

  func shutDown(_ id: String) async throws {
    _ = try await simctl("shutdown", id)
  }

  func screenshot(
    _ request: ScreenshotRequest,
    to file: URL
  ) async throws {
    let display = request.display.map { ["--display=\($0)"] } ?? []
    _ = try await simctl(
      ["io", request.simulatorID, "screenshot", "--type=png"] + display
        + [file.path(percentEncoded: false)])
  }

  func log(
    _ request: LogRequest,
    onData: @escaping @Sendable (Data) async throws -> Void
  ) async throws {
    let teardown = [
      TeardownStep.gracefulShutDown(
        toProcessGroup: true, allowedDurationToNextStep: Self.stopGracePeriod)
    ]
    var options = PlatformOptions()
    options.createSession = true
    options.teardownSequence = teardown
    let message = Mutex(Data())
    let result = try await run(
      .path("/usr/bin/xcrun"),
      arguments: Arguments(["simctl", "spawn", request.simulatorID] + request.command),
      platformOptions: options, input: .none, output: .sequence, error: .sequence
    ) { execution in
      try await execution.forwardOutput(stoppingWith: teardown, toStandardOutput: onData) { data in
        message.withLock { $0.append(data.prefix(Self.messageLimit - $0.count)) }
      }
    }
    guard result.terminationStatus.isSuccess else {
      throw SimctlError(
        command: "log", message: message.withLock { String(decoding: $0, as: UTF8.self) })
    }
  }

  private func simctl(_ arguments: String...) async throws -> String {
    try await simctl(arguments)
  }

  private func simctl(_ arguments: [String]) async throws -> String {
    let result = try await run(
      .path("/usr/bin/xcrun"),
      arguments: Arguments(["simctl"] + arguments),
      output: .string(limit: 16 * 1024 * 1024),
      error: .string(limit: Self.messageLimit))
    guard result.terminationStatus.isSuccess else {
      throw SimctlError(command: arguments[0], message: result.standardError)
    }
    return result.standardOutput
  }
}

struct SimctlList: Decodable {
  struct Named: Decodable {
    let identifier: String
    let name: String
  }

  struct Device: Decodable {
    let udid: String
    let name: String
    let state: String
    let isAvailable: Bool?
    let deviceTypeIdentifier: String?
  }

  let devicetypes: [Named]
  let runtimes: [Named]
  let devices: [String: [Device]]

  static func devices(from data: Data) throws -> [SimulatorDevice] {
    let list = try JSONDecoder().decode(SimctlList.self, from: data)
    let types = Dictionary(list.devicetypes.map { ($0.identifier, $0.name) }) { first, _ in first }
    let runtimes = Dictionary(list.runtimes.map { ($0.identifier, $0.name) }) { first, _ in first }
    return list.devices.flatMap { runtime, devices in
      devices.filter { $0.isAvailable == true }.map { device in
        SimulatorDevice(
          id: device.udid,
          name: device.name,
          type: device.deviceTypeIdentifier.flatMap { types[$0] } ?? device.name,
          runtime: runtimes[runtime] ?? runtime,
          isBooted: device.state != "Shutdown")
      }
    }
    .sorted {
      let order = $0.runtime.localizedStandardCompare($1.runtime)
      guard order == .orderedSame else { return order == .orderedDescending }
      return $0.name.localizedStandardCompare($1.name) == .orderedAscending
    }
  }
}
