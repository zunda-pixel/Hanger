import ArgumentParser
import Foundation
import HangerClient
import HangerCore

struct SimulatorCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "sim",
    abstract: "Borrow the simulators this Mac already has.",
    subcommands: [List.self, Take.self, Release.self]
  )

  struct List: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "List simulators and who is using them.")

    func run() async throws {
      print(SimulatorTable.render(try await DaemonClient().simulators()))
    }
  }

  struct Take: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Borrow a simulator, waiting for one if they are all in use.",
      discussion: """
        Prints the simulator's UDID once it has booted. It is returned with `hanger sim release`, or \
        when its holder ends. The holder is the Hanger session this runs in. Outside a session, \
        name a process with `--owner-pid $$`.
        """)

    @Option(help: "A device type such as “iPhone 18 Pro”, a simulator's name, or a UDID.")
    var device: String?

    @OptionGroup var owner: OwnerOptions

    func run() async throws {
      let notice = Task {
        try await Task.sleep(for: .seconds(1))
        FileHandle.standardError.write(Data("Waiting for a simulator…\n".utf8))
      }
      defer { notice.cancel() }
      let simulator = try await DaemonClient().takeSimulator(
        SimulatorRequest(device: device, holder: try owner.holder))
      print(simulator.id)
    }
  }

  struct Release: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Return a simulator.",
      discussion: "Without a UDID, returns the one the current session or process holds.")

    @Argument(help: "The simulator's UDID.")
    var id: String?

    @OptionGroup var owner: OwnerOptions

    func run() async throws {
      let released = try await DaemonClient().releaseSimulator(
        id.map(SimulatorRelease.device) ?? .heldBy(try owner.holder))
      if released.isEmpty { throw ValidationError("Nothing to release.") }
      released.forEach { print($0) }
    }
  }
}

struct OwnerOptions: ParsableArguments {
  @Option(help: "Tie the simulator to this process instead.")
  var ownerPID: Int32?

  var holder: SimulatorHolder {
    get throws {
      try Self.holder(ownerPID: ownerPID, environment: ProcessInfo.processInfo.environment)
    }
  }

  static func holder(
    ownerPID: Int32?,
    environment: [String: String]
  ) throws -> SimulatorHolder {
    if let ownerPID { return .process(ownerPID) }
    if let session = environment["HANGER_SESSION_ID"].flatMap(UUID.init(uuidString:)) {
      return .session(session)
    }
    throw ValidationError(
      "Outside a Hanger session, say which process holds the simulator: --owner-pid $$")
  }
}

enum SimulatorTable {
  static func render(_ overview: SimulatorOverview) -> String {
    let rows = overview.simulators.map { simulator in
      [
        simulator.device.name, simulator.device.runtime, describe(simulator.availability),
        simulator.device.isBooted ? "booted" : "off", simulator.device.id,
      ]
    }
    let table = Columns.align([["NAME", "RUNTIME", "USE", "STATE", "UDID"]] + rows)
    let waiting = overview.waiting.map {
      "Waiting: \(describe($0.holder)) for \($0.device ?? "any simulator")"
    }
    return ([table] + waiting).joined(separator: "\n")
  }

  static func describe(_ availability: SimulatorAvailability) -> String {
    switch availability {
    case .free: "free"
    case .lent(let holder): describe(holder)
    case .usedOutsideHanger: "in use outside Hanger"
    }
  }

  static func describe(_ holder: SimulatorHolder) -> String {
    switch holder {
    case .session(let id): "session \(id.uuidString.prefix(8).lowercased())"
    case .process(let id): "process \(id)"
    }
  }
}
