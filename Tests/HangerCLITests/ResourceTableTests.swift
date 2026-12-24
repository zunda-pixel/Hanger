import HangerCore
import Testing

@testable import hanger

@Suite struct ResourceTableTests {
  private func host(_ name: String) -> PairedHost {
    PairedHost(id: name, name: name, address: HostAddress(name: "127.0.0.1"))
  }

  @Test func tellsMacsThatAreOfflineFromOnesThatDoNotAnswer() {
    let hosts = [
      HostResources(
        host: nil,
        resources: ResourceSnapshot(
          coreCount: 8, processorUsage: 0.5, memoryByteCount: 16 << 30,
          availableMemoryByteCount: 4 << 30, availableDiskByteCount: nil)),
      HostResources(host: host("Studio"), isReachable: false, resources: nil),
      HostResources(host: host("mini"), resources: nil),
    ]
    let lines = ResourceTable.render(hosts).split(separator: "\n")
    #expect(lines[1].hasPrefix("this Mac  50% of 8 cores"))
    #expect(lines[1].hasSuffix("unknown"))
    #expect(lines[2].contains("offline"))
    #expect(lines[3].contains("unknown"))
    let warnings = ResourceTable.warnings(about: hosts)
    #expect(warnings.count == 2)
    #expect(warnings.first == "Studio could not be reached.")
  }
}
