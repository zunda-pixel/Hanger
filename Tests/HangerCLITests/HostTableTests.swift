import HangerCore
import Testing

@testable import hanger

@Suite struct HostTableTests {
  private let nearby = [
    NearbyHost(id: "aaaaaaaa11", name: "Mac Studio", isPaired: false),
    NearbyHost(id: "bbbbbbbb22", name: "Mac mini", isPaired: false),
    NearbyHost(id: "cccccccc33", name: "Mac mini", isPaired: true),
  ]

  @Test(arguments: [
    ("mac studio", PairingTarget.nearby(id: "aaaaaaaa11")),
    ("cccccccc", .nearby(id: "cccccccc33")),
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

  @Test(arguments: ["Mac mini", "Mac Pro"])
  func refusesUnclearNames(text: String) async {
    await #expect(throws: (any Error).self) { try await HostTable.target(text) { nearby } }
  }
}
