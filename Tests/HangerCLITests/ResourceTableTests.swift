import HangerCore
import Testing

@testable import hanger

@Suite struct ResourceTableTests {
  private func host(_ name: String) -> PairedHost {
    PairedHost(id: name, name: name, address: HostAddress(name: "127.0.0.1"))
  }

  @Test func tellsMacsThatAreOfflineFromOnesThatDoNotAnswer() {
    let lines = ResourceTable.render([
      HostResources(
        host: nil,
        resources: ResourceSnapshot(
          coreCount: 8, processorUsage: 0.5, memoryByteCount: 16 << 30,
          availableMemoryByteCount: 4 << 30, availableDiskByteCount: nil)),
      HostResources(host: host("Studio"), isReachable: false, resources: nil),
      HostResources(host: host("mini"), resources: nil),
    ]).split(separator: "\n")
    #expect(lines[1].hasPrefix("this Mac  50% of 8 cores"))
    #expect(lines[1].hasSuffix("unknown"))
    #expect(lines[2].contains("offline"))
    #expect(lines[3].contains("unknown"))
  }
}
