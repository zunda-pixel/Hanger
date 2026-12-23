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

  @Test func returnsToTheSelectedMacAfterAFailure() async throws {
    let monitor = HostMonitor { [] }
    let controller = MainWindowController(monitor: monitor)
    let hosts = [
      HostResources(host: nil, resources: resources()),
      HostResources(host: studio, resources: resources()),
    ]
    controller.show(.loaded(hosts))
    let table = try table(in: controller)
    table.selectRowIndexes([1], byExtendingSelection: false)
    controller.show(.failed("No answer."))
    #expect(table.numberOfRows == 0)
    controller.show(.loaded(hosts))
    #expect(table.selectedRow == 1)
  }

  @Test func keepsTheWindowSizeWhenANameIsLong() throws {
    let controller = MainWindowController(monitor: HostMonitor { [] })
    let window = try #require(controller.window)
    window.layoutIfNeeded()
    let size = window.frame.size
    let host = PairedHost(
      id: "long", name: String(repeating: "Mac ", count: 16),
      address: HostAddress(name: "127.0.0.1"))
    let detail = try #require(
      (controller.contentViewController as? NSSplitViewController)?.splitViewItems.last?
        .viewController as? HostDetailViewController)
    detail.show(HostSummary(HostResources(host: host, resources: resources())))
    window.layoutIfNeeded()
    #expect(window.frame.size == size)
  }

  @Test func namesTheMacThatNeedsAnUpdate() {
    let host = HostSummary(HostResources(host: studio, resources: nil))
    #expect(host.status.contains("Update Hanger on Mac Studio"))
  }

  @Test func looksAgainOnlyWhileActive() async throws {
    let hosts = Hosts([])
    let monitor = HostMonitor(interval: .milliseconds(10)) { await hosts.value }
    monitor.isActive = true
    let deadline = ContinuousClock.now + .seconds(5)
    while await hosts.readCount < 3, .now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(await hosts.readCount >= 3)
    monitor.isActive = false
    try await Task.sleep(for: .milliseconds(50))
    let count = await hosts.readCount
    try await Task.sleep(for: .milliseconds(200))
    #expect(await hosts.readCount == count)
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
