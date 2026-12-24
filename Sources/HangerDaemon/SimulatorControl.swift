import Foundation
import HangerCore
import Subprocess
import System

protocol SimulatorControl: Sendable {
  func devices() async throws -> [SimulatorDevice]
  func boot(_ id: String) async throws
  func shutDown(_ id: String) async throws
}

struct SimctlError: Error, CustomStringConvertible {
  let description: String
}

struct SimctlControl: SimulatorControl {
  func devices() async throws -> [SimulatorDevice] {
    try SimctlList.devices(from: Data(try await simctl("list", "-j").utf8))
  }

  func boot(_ id: String) async throws {
    _ = try await simctl("bootstatus", id, "-b")
  }

  func shutDown(_ id: String) async throws {
    _ = try await simctl("shutdown", id)
  }

  private func simctl(_ arguments: String...) async throws -> String {
    let result = try await run(
      .path("/usr/bin/xcrun"),
      arguments: Arguments(["simctl"] + arguments),
      output: .string(limit: 16 * 1024 * 1024),
      error: .string(limit: 1024 * 1024))
    guard result.terminationStatus.isSuccess else {
      let message = result.standardError.trimmingCharacters(in: .whitespacesAndNewlines)
      throw SimctlError(description: "simctl \(arguments[0]) failed: \(message)")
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
