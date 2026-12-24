import HangerCore
import Testing

@Suite struct PairedHostTests {
  @Test(arguments: [
    ("mac-b.local", "mac-b.local", 7423, "mac-b.local"),
    ("100.64.0.2:9000", "100.64.0.2", 9000, "100.64.0.2:9000"),
    ("fd7a::1", "fd7a::1", 7423, "[fd7a::1]"),
    ("[fd7a::1]:9000", "fd7a::1", 9000, "[fd7a::1]:9000"),
  ])
  func readsAddresses(
    text: String,
    name: String,
    port: UInt16,
    description: String
  ) throws {
    let address = try #require(HostAddress(text))
    #expect(address == HostAddress(name: name, port: port))
    #expect(address.description == description)
  }

  @Test(arguments: ["", ":9000", "mac:0", "mac:x", "mac:70000", "[fd7a::1", "[::1]x", "a b"])
  func rejectsBadAddresses(text: String) {
    #expect(HostAddress(text) == nil)
  }

  @Test func readsCodesAsPeopleTypeThem() throws {
    let code = PairingCode()
    #expect(PairingCode(code.description) == code)
    #expect(PairingCode(" \(code.characters.lowercased()) ") == code)
    #expect(PairingCode("oil0-0000-0000-0000")?.characters == "0110000000000000")
    #expect(PairingCode("1234") == nil)
    #expect(PairingCode("UUUU-UUUU-UUUU-UUUU") == nil)
  }
}
