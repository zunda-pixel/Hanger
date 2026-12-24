public import ArgumentParser
import Foundation
import HangerClient
public import HangerCore

struct SimulatorCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "sim",
    abstract: "Borrow the simulators this Mac already has.",
    subcommands: [List.self, Take.self, Release.self, Screenshot.self, Log.self]
  )

  struct List: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "List simulators and who is using them.")

    @Option(help: "The paired Mac to ask, by name or ID.")
    var on: String?

    func run() async throws {
      print(SimulatorTable.render(try await HostTable.client(on: on).simulators()))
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

extension SimulatorCommand {
  struct Screenshot: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Save what a running simulator shows as a PNG file.")

    @Argument(help: "The file to write, or - for standard output.")
    var file: String

    @OptionGroup var target: RunningSimulatorOptions

    @Option(help: "Which display to capture, for simulators that have several.")
    var display: String?

    func run() async throws {
      let (client, id) = try await target.resolve()
      let image = try await client.screenshot(ScreenshotRequest(simulatorID: id, display: display))
      if file == "-" {
        try FileHandle.standardOutput.write(contentsOf: image)
      } else {
        try image.write(to: URL(filePath: file))
      }
    }
  }

  struct Log: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Follow a running simulator's log.",
      discussion: """
        Prints new entries until you press Ctrl-C. With --last, prints past ones and ends.

        EXAMPLE:
          hanger sim log --on "Mac Studio" --predicate 'subsystem == "com.example.App"'
        """)

    @OptionGroup var target: RunningSimulatorOptions

    @Option(help: "Print the entries of this long ago until now, such as 30s, 5m or 1h.")
    var last: String?

    @Option(help: "How much detail to include: default, info or debug.")
    var level = LogRequest.Level.default

    @Option(help: "Only entries that match. See `log help predicates`.")
    var predicate: String?

    func run() async throws {
      let (client, id) = try await target.resolve()
      let request = LogRequest(simulatorID: id, level: level, predicate: predicate, past: last)
      try await client.log(request) { try FileHandle.standardOutput.write(contentsOf: $0) }
    }
  }
}

extension LogRequest.Level: ExpressibleByArgument {}

struct RunningSimulatorOptions: ParsableArguments {
  @Option(help: "A device type, a simulator's name, or a UDID. Needed when several are running.")
  var device: String?

  @Option(help: "The paired Mac it runs on, by name or ID.")
  var on: String?

  func resolve() async throws -> (client: DaemonClient, id: String) {
    let client = try await HostTable.client(on: on)
    let session = ProcessInfo.processInfo.environment["HANGER_SESSION_ID"].flatMap(UUID.init)
    let id = try Self.find(
      device, heldBy: client.isLocal ? session.map(SimulatorHolder.session) : nil,
      in: try await client.simulators())
    return (client, id)
  }

  static func find(
    _ query: String?,
    heldBy holder: SimulatorHolder?,
    in overview: SimulatorOverview
  ) throws -> String {
    let running = overview.simulators.filter(\.device.isBooted)
    let matches = running.filter { $0.device.matches(query) }
    let held = matches.first { holder.map(SimulatorAvailability.lent) == $0.availability }
    if let match = held ?? (matches.count == 1 ? matches[0] : nil) { return match.device.id }
    guard !running.isEmpty else { throw ValidationError("No simulator is running there.") }
    let names = (matches.isEmpty ? running : matches)
      .map { "\($0.device.name) (\($0.device.id))" }.joined(separator: ", ")
    throw ValidationError(
      matches.isEmpty
        ? "No running simulator matches “\(query ?? "")”. Running: \(names)."
        : "Several simulators are running. Choose one with --device: \(names).")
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
