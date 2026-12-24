import HangerCore
import Testing

@testable import hanger

@Suite struct HostTableTests {
  private let nearby = [
    NearbyHost(id: "aaaaaaaa11", name: "Mac Studio", isPaired: false),
    NearbyHost(id: "bbbbbbbb22", name: "Mac mini", isPaired: false),
    NearbyHost(id: "cccccccc33", name: "Mac mini", isPaired: true),
    NearbyHost(id: "dddddddd44", name: "Office Mac 1.0", isPaired: false),
  ]

  @Test(arguments: [
    ("mac studio", PairingTarget.nearby(id: "aaaaaaaa11")),
    ("cccccccc", .nearby(id: "cccccccc33")),
    ("Office Mac 1.0", .nearby(id: "dddddddd44")),
    ("studio", .address(HostAddress(name: "studio"))),
    ("mac-studio.local", .address(HostAddress(name: "mac-studio.local"))),
    ("100.64.0.1:9000", .address(HostAddress(name: "100.64.0.1", port: 9000))),
  ])
  func findsTheMacToPairWith(
    text: String,
    target: PairingTarget
  ) async throws {
    #expect(try await HostTable.target(text) { nearby } == target)
  }

  @Test func showsEnoughOfAnIDToTellMacsApart() async throws {
    let hosts = ["aaaaaaaa11", "aaaaaaaa12"].map { NearbyHost(id: $0, name: "Mac", isPaired: false) }
    #expect(HostTable.render(hosts).contains("aaaaaaaa11"))
    #expect(try await HostTable.target("aaaaaaaa12") { hosts } == .nearby(id: "aaaaaaaa12"))
  }

  private struct BrowsingFailure: Error {}

  @Test func usesAnAddressWhenLookingForMacsFails() async throws {
    let target = try await HostTable.target("studio") { throw BrowsingFailure() }
    #expect(target == .address(HostAddress(name: "studio")))
    await #expect(throws: BrowsingFailure.self) {
      try await HostTable.target("Mac Studio") { throw BrowsingFailure() }
    }
  }

  @Test(arguments: ["Mac mini", "Mac Pro"])
  func refusesUnclearNames(text: String) async {
    await #expect(throws: (any Error).self) { try await HostTable.target(text) { nearby } }
  }
}
