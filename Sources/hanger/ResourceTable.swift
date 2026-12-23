import Foundation
import HangerCore

enum ResourceTable {
  static func render(_ hosts: [HostResources]) -> String {
    Columns.align(
      [["HOST", "CPU", "MEMORY FREE", "PRESSURE", "HEAT", "DISK FREE"]]
        + hosts.map { host in
          guard let resources = host.resources else {
            return [name(of: host), host.isReachable ? "unknown" : "offline", "", "", "", ""]
          }
          return [
            name(of: host),
            "\(percentage(resources.processorUsage)) of \(resources.coreCount) cores",
            "\(size(resources.availableMemoryByteCount)) of \(size(resources.memoryByteCount))",
            resources.memoryPressure.rawValue, resources.thermalPressure.rawValue,
            resources.availableDiskByteCount?.formatted(.byteCount(style: .file)) ?? "unknown",
          ]
        })
  }

  static func warnAboutMissing(_ hosts: [HostResources]) {
    for line in warnings(about: hosts) {
      FileHandle.standardError.write(Data("\(line)\n".utf8))
    }
  }

  static func warnings(about hosts: [HostResources]) -> [String] {
    hosts.filter { $0.resources == nil }.map {
      $0.isReachable
        ? "\(name(of: $0)) did not report its load. Update Hanger on it if it is older."
        : "\(name(of: $0)) could not be reached."
    }
  }

  static func renderSessions(_ hosts: [HostResources]) -> String {
    let rows = hosts.flatMap { host in
      (host.resources?.sessions ?? []).sorted { $0.memoryByteCount > $1.memoryByteCount }.map {
        [
          String($0.sessionID.uuidString.prefix(8)).lowercased(), percentage($0.coreUsage),
          size($0.memoryByteCount), name(of: host),
        ]
      }
    }
    return rows.isEmpty ? "" : Columns.align([["SESSION", "CPU", "MEMORY", "HOST"]] + rows)
  }

  private static func name(of host: HostResources) -> String { host.host?.name ?? "this Mac" }

  private static func percentage(_ value: Double) -> String {
    value.formatted(.percent.precision(.fractionLength(0)))
  }

  private static func size(_ byteCount: Int64) -> String {
    byteCount.formatted(.byteCount(style: .memory))
  }
}
