import AppKit
import HangerCore
import Testing

@testable import HangerUI

@MainActor
@Suite struct HostViewsTests {
  private let studio = PairedHost(
    id: "studio", name: "Mac Studio", address: HostAddress(name: "127.0.0.1"))

  private func resources(
    usage: Double = 0.25,
    pressure: MemoryPressure = .normal
  ) -> ResourceSnapshot {
    ResourceSnapshot(
      coreCount: 10, processorUsage: usage, memoryByteCount: 16 << 30,
      availableMemoryByteCount: 4 << 30, memoryPressure: pressure, thermalPressure: .serious,
      availableDiskByteCount: 80_000_000_000)
  }

  private func texts(in view: NSView?) -> [String] {
    guard let view, !view.isHidden else { return [] }
    let own = (view as? NSTextField).map { [$0.stringValue] } ?? []
    return own + view.subviews.flatMap { texts(in: $0) }
  }

  private func texts(in controller: MainWindowController) -> [String] {
    texts(in: controller.window?.contentView)
  }

  private func table(in controller: MainWindowController) throws -> NSTableView {
    func find(_ view: NSView) -> NSTableView? {
      view as? NSTableView ?? view.subviews.lazy.compactMap(find).first
    }
    let content = try #require(controller.window?.contentView)
    content.layoutSubtreeIfNeeded()
    return try #require(find(content))
  }

  @Test func summarizesTheLoad() throws {
    let load = try #require(
      HostSummary(HostResources(host: studio, resources: resources(pressure: .critical))).load)
    #expect(load.processor.value == 0.25)
    #expect(load.memory.value == 0.75)
    #expect(load.memory.level == .critical)
    #expect(load.memory.text.hasSuffix("critically short"))
    #expect(load.temperatureLevel == .warning)
    let offline = HostSummary(HostResources(host: studio, isReachable: false, resources: nil))
    #expect(offline.status == "Offline")
    #expect(offline.load == nil)
  }

  @Test func keepsTheSelectionWhenMacsComeAndGo() async throws {
    let hosts = Hosts([HostResources(host: nil, resources: resources())])
    let monitor = HostMonitor { await hosts.value }
    let controller = MainWindowController(monitor: monitor)
    await monitor.refresh()
    controller.show(monitor.state)
    let table = try table(in: controller)
    #expect(table.selectedRow == 0)

    await hosts.set([
      HostResources(host: nil, resources: resources()),
      HostResources(host: studio, resources: resources()),
    ])
    await monitor.refresh()
    controller.show(monitor.state)
    table.selectRowIndexes([1], byExtendingSelection: false)
    #expect(texts(in: controller).contains("25% of 10 cores"))

    await hosts.set([
      HostResources(host: nil, resources: resources()),
      HostResources(host: studio, isReachable: false, resources: nil),
    ])
    await monitor.refresh()
    controller.show(monitor.state)
    #expect(table.selectedRow == 1)
    #expect(!texts(in: controller).contains("25% of 10 cores"))

    await hosts.set([HostResources(host: nil, resources: resources(usage: 0.5))])
    await monitor.refresh()
    controller.show(monitor.state)
    #expect(table.selectedRow == 0)
    #expect(texts(in: controller).contains("50% of 10 cores"))
  }

  @Test func saysWhatToDoWhenTheDaemonIsNotRunning() async {
    struct Failure: Error, CustomStringConvertible { let description = "Start hangerd." }
    let monitor = HostMonitor { throw Failure() }
    let controller = MainWindowController(monitor: monitor)
    await monitor.refresh()
    controller.show(monitor.state)
    #expect(texts(in: controller).contains("Start hangerd."))
  }

  @Test func looksAgainOnlyWhileActive() async throws {
    let hosts = Hosts([])
    let monitor = HostMonitor { await hosts.value }
    monitor.isActive = true
    for await state in Observations({ monitor.state }) where state != .loading { break }
    monitor.isActive = false
    let count = await hosts.readCount
    try await Task.sleep(for: .milliseconds(100))
    #expect(await hosts.readCount == count)
    #expect(count == 1)
  }
}

private actor Hosts {
  private var hosts: [HostResources]
  private(set) var readCount = 0

  init(_ hosts: [HostResources]) { self.hosts = hosts }

  var value: [HostResources] {
    readCount += 1
    return hosts
  }

  func set(_ hosts: [HostResources]) { self.hosts = hosts }
}
