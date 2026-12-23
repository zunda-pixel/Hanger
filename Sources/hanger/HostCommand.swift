import ArgumentParser
import Foundation
import HangerClient
import HangerCore

struct HostCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "host",
    abstract: "Pair this Mac with your other Macs.",
    subcommands: [List.self, Status.self, Nearby.self, Invite.self, Pair.self, Remove.self]
  )

  struct List: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "List paired Macs.")

    func run() async throws {
      let hosts = try await DaemonClient().hosts()
      print(hosts.isEmpty ? "No paired Macs." : HostTable.render(hosts))
    }
  }

  struct Status: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Show how busy this Mac and the paired ones are.")

    func run() async throws {
      let hosts = try await DaemonClient().resourcesEverywhere()
      print(ResourceTable.render(hosts))
      let sessions = ResourceTable.renderSessions(hosts)
      if !sessions.isEmpty { print("\n\(sessions)") }
      ResourceTable.warnAboutMissing(hosts)
    }
  }

  struct Nearby: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Look for Macs on the local network.",
      discussion: "Shows Macs that have an invitation open, or are paired with a Mac.")

    func run() async throws {
      let hosts = try await DaemonClient().nearbyHosts()
      print(
        hosts.isEmpty
          ? "No Macs found. Run `hanger host invite` on the other Mac first."
          : HostTable.render(hosts))
    }
  }

  struct Invite: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Let another Mac pair with this one.",
      discussion: """
        A paired Mac can run any command on this one, as you. Only give the code to a Mac you own. \
        It works once, for ten minutes.
        """)

    func run() async throws {
      let invitation = try await DaemonClient().inviteHost()
      let port = invitation.port == HostAddress.defaultPort ? "" : ":\(invitation.port)"
      print(
        """
        On a Mac on the same network, run:

          hanger host pair \(HostTable.shortID(invitation.hostID)) \(invitation.code)

        Over Tailscale, use this Mac's Tailscale name or address:

          hanger host pair <address>\(port) \(invitation.code)
        """)
    }
  }

  struct Pair: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Pair with a Mac that ran `hanger host invite`.",
      discussion: "Each Mac can then run any command on the other one, as you.")

    @Argument(help: "The other Mac's name in `hanger host nearby`, or its address, with :port if it is not the usual one.")
    var address: String

    @Argument(help: "The code it shows. Leave it out to be asked for it.")
    var code: String?

    func run() async throws {
      if code == nil { print("Code: ", terminator: "") }
      guard let code = PairingCode(code ?? readLine() ?? "") else {
        throw ValidationError("A code has \(PairingCode.length) letters and digits.")
      }
      let client = DaemonClient()
      let target = try await HostTable.target(address) { try await client.nearbyHosts() }
      let host = try await client.pairHost(target, code: code)
      print("Paired with \(host.name).")
    }
  }

  struct Remove: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Stop trusting a paired Mac.",
      discussion: "Run it on the other Mac too, which otherwise keeps trusting this one.")

    @Argument(help: "The Mac's name, or the start of its ID.")
    var host: String

    func run() async throws {
      let client = DaemonClient()
      let match = try HostTable.find(host, in: try await client.pairedHosts())
      print("Removed \(try await client.removeHost(match.id).name).")
    }
  }
}

enum HostTable {
  static let automatic = "auto"

  static func leastBusy() async throws -> DaemonClient {
    let client = DaemonClient()
    let hosts = try await client.resourcesEverywhere()
    ResourceTable.warnAboutMissing(hosts)
    guard let best = Placement.best(among: hosts) else {
      throw ValidationError("No Mac reported its load.")
    }
    let name = best.host?.name ?? "this Mac"
    FileHandle.standardError.write(Data("Running on \(name).\n".utf8))
    return best.host.map { client.on($0.id) } ?? client
  }

  static func client(on host: String?) async throws -> DaemonClient {
    let client = DaemonClient()
    guard let host else { return client }
    return client.on(try find(host, in: try await client.pairedHosts()).id)
  }

  static func render(_ hosts: [HostStatus]) -> String {
    Columns.align(
      [["ID", "NAME", "STATE", "ADDRESS"]]
        + hosts.map {
          [
            shortID($0.host.id), $0.host.name, $0.isReachable ? "online" : "offline",
            $0.host.address.description,
          ]
        })
  }

  private static let shortIDLength = 8

  static func shortID(_ id: String) -> String { String(id.prefix(shortIDLength)) }

  static func render(_ hosts: [NearbyHost]) -> String {
    let longest = hosts.map(\.id.count).max() ?? 0
    let length =
      (shortIDLength...max(shortIDLength, longest)).first { length in
        Set(hosts.map { $0.id.prefix(length) }).count == Set(hosts.map(\.id)).count
      } ?? longest
    return Columns.align(
      [["ID", "NAME", "PAIRED"]]
        + hosts.map { [String($0.id.prefix(length)), $0.name, $0.isPaired ? "yes" : "no"] })
  }

  static func target(
    _ text: String,
    nearby: () async throws -> [NearbyHost]
  ) async throws -> PairingTarget {
    let address = HostAddress(text)
    let found: [NearbyHost]
    do {
      found = try await nearby()
    } catch where address != nil {
      found = []
    }
    let matches = found.filter {
      $0.name.caseInsensitiveCompare(text) == .orderedSame || ($0.id.hasPrefix(text) && text.count >= shortIDLength)
    }
    if matches.count > 1 {
      throw ValidationError("Several Macs are called “\(text)”. Use the ID in `hanger host nearby`.")
    }
    if let match = matches.first { return .nearby(id: match.id) }
    guard let address else {
      throw ValidationError("No Mac called “\(text)” was found. See `hanger host nearby`.")
    }
    return .address(address)
  }

  static func find(
    _ text: String,
    in hosts: [PairedHost]
  ) throws -> PairedHost {
    let named = hosts.filter { $0.name == text }
    let matches =
      named.isEmpty ? hosts.filter { !text.isEmpty && $0.id.hasPrefix(text.lowercased()) } : named
    guard let match = matches.first else {
      throw ValidationError("No paired Mac is called “\(text)”. See `hanger host list`.")
    }
    guard matches.count == 1 else {
      throw ValidationError("Several paired Macs match “\(text)”. Use the ID.")
    }
    return match
  }
}
