import Foundation
import HangerCore

struct SimulatorRow: Equatable {
  enum Kind: Equatable {
    case waiting
    case used
    case free
  }

  let kind: Kind
  let name: String
  let runtime: String
  let use: String
  let detail: String

  static func rows(
    for overview: SimulatorOverview,
    sessions: [SessionSummary]
  ) -> [SimulatorRow] {
    func describe(_ holder: SimulatorHolder) -> String {
      switch holder {
      case .session(let id):
        sessions.first { $0.id == id }.map { "\($0.title) (\($0.agent.title))" }
          ?? "Session \(id.uuidString.prefix(8).lowercased())"
      case .process(let id): "Process \(id)"
      }
    }
    let waiting = overview.waiting.map { request in
      let device = overview.simulators.map(\.device).first {
        request.device == $0.id
      }
      return SimulatorRow(
        kind: .waiting, name: device?.name ?? request.device ?? "Any simulator",
        runtime: device?.runtime ?? "", use: "\(describe(request.holder)) is waiting",
        detail: request.device ?? "")
    }
    let simulators = overview.simulators.map { simulator in
      let (kind, use): (Kind, String) =
        switch simulator.availability {
        case .free: (.free, simulator.device.isBooted ? "Free, still running" : "Free")
        case .lent(let holder): (.used, describe(holder))
        case .usedOutsideHanger: (.used, "In use outside Hanger")
        }
      return SimulatorRow(
        kind: kind, name: simulator.device.name, runtime: simulator.device.runtime, use: use,
        detail: simulator.device.id)
    }
    return waiting + simulators.filter { $0.kind == .used }
      + simulators.filter { $0.kind == .free }
  }
}
