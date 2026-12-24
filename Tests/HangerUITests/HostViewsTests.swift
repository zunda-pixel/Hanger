import AppKit
import HangerClient
import HangerCore
import SwiftTerm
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

  private func window(for monitor: HostMonitor) -> MainWindowController {
    MainWindowController(
      monitor: monitor, client: DaemonClient(paths: HangerPaths(root: URL(filePath: "/tmp/none"))))
  }

  private func overview(
    _ host: PairedHost?,
    _ resources: ResourceSnapshot,
    _ sessions: [Session] = []
  ) -> HostOverview {
    HostOverview(resources: HostResources(host: host, resources: resources), sessions: sessions)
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
      if let table = view as? NSTableView, table.accessibilityLabel() == "Macs and sessions" {
        return table
      }
      return view.subviews.lazy.compactMap(find).first
    }
    let content = try #require(controller.window?.contentView)
    content.layoutSubtreeIfNeeded()
    return try #require(find(content))
  }

  @Test func aClickInTheSidebarLetsTheUserTypeInTheSession() async throws {
    let session = Session(agent: .claude, workingDirectory: "/src/app")
    let host = overview(nil, resources(), [session])
    let monitor = HostMonitor { [host] }
    await monitor.refresh()
    let controller = window(for: monitor)
    let window = try #require(controller.window)
    let split = try #require(controller.contentViewController as? NSSplitViewController)
    let sidebar = try #require(split.splitViewItems.first?.viewController.view as? NSScrollView)
    let table = try #require(sidebar.documentView as? NSTableView)

    table.selectRowIndexes([1], byExtendingSelection: false)
    #expect(table.sendAction(table.action, to: table.target))
    // The table takes the focus after it has sent its action.
    window.makeFirstResponder(table)
    let deadline = ContinuousClock.now + .seconds(5)
    while !(controller.window?.firstResponder is TerminalView), .now < deadline {
      try await Task.sleep(for: .milliseconds(1))
    }
    #expect(controller.window?.firstResponder is TerminalView)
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
    let hosts = Hosts([overview(nil, resources())])
    let monitor = HostMonitor { await hosts.value }
    let controller = window(for: monitor)
    await monitor.refresh()
    controller.show(monitor.state)
    let table = try table(in: controller)
    #expect(table.selectedRow == 0)

    await hosts.set([
      overview(nil, resources()),
      overview(studio, resources()),
    ])
    await monitor.refresh()
    controller.show(monitor.state)
    table.selectRowIndexes([1], byExtendingSelection: false)
    #expect(texts(in: controller).contains("25% of 10 cores"))

    await hosts.set([
      overview(nil, resources()),
      HostOverview(
        resources: HostResources(host: studio, isReachable: false, resources: nil)),
    ])
    await monitor.refresh()
    controller.show(monitor.state)
    #expect(table.selectedRow == 1)
    #expect(!texts(in: controller).contains("25% of 10 cores"))

    await hosts.set([overview(nil, resources(usage: 0.5))])
    await monitor.refresh()
    controller.show(monitor.state)
    #expect(table.selectedRow == 0)
    #expect(texts(in: controller).contains("50% of 10 cores"))
  }

  @Test func saysWhatToDoWhenTheDaemonIsNotRunning() async {
    struct Failure: Error, CustomStringConvertible { let description = "Start hangerd." }
    let monitor = HostMonitor { throw Failure() }
    let controller = window(for: monitor)
    await monitor.refresh()
    controller.show(monitor.state)
    #expect(texts(in: controller).contains("Start hangerd."))
  }

  @Test func returnsToTheSelectedMacAfterAFailure() async throws {
    let monitor = HostMonitor { [] }
    let controller = window(for: monitor)
    let hosts = [
      overview(nil, resources()),
      overview(studio, resources()),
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
    let controller = window(for: HostMonitor { [] })
    let window = try #require(controller.window)
    window.layoutIfNeeded()
    let size = window.frame.size
    let host = PairedHost(
      id: "long", name: String(repeating: "Mac ", count: 16),
      address: HostAddress(name: "127.0.0.1"))
    let detail = try #require(
      ((controller.contentViewController as? NSSplitViewController)?.splitViewItems.last?
        .viewController as? ContentViewController)?.current as? HostDetailViewController)
    detail.show(HostSummary(HostResources(host: host, resources: resources())), sessions: [])
    window.layoutIfNeeded()
    #expect(window.frame.size == size)
  }

  @Test func namesTheMacThatNeedsAnUpdate() {
    let host = HostSummary(HostResources(host: studio, resources: nil))
    #expect(host.status.contains("Update Hanger on Mac Studio"))
  }

  @Test func listsSessionsUnderTheirMac() throws {
    let mine = Session(agent: .claude, workingDirectory: "/src/app", state: .waitingForInput)
    let theirs = Session(agent: .codex, workingDirectory: "/src/site", state: .exited(code: 1))
    let rows = SidebarRow.rows(for: [
      overview(nil, resources(), [mine]), overview(studio, resources(), [theirs]),
    ])
    #expect(
      rows.map(\.id) == [
        .host("local"), .session(mine.id, host: "local"), .host("studio"),
        .session(theirs.id, host: "studio"),
      ])
    let summaries = rows.compactMap { if case .session(let session) = $0 { session } else { nil } }
    #expect(summaries.map(\.title) == ["app", "site"])
    #expect(summaries.map(\.status) == ["Claude Code · Waiting for you", "Codex · Exited (1)"])
    // A session that is gone leaves its Mac selected.
    #expect(SidebarRow.selection(of: .session(UUID(), host: "studio"), in: rows) == 2)
    #expect(SidebarRow.selection(of: .host("gone"), in: rows) == 0)
    #expect(SidebarRow.selection(of: nil, in: []) == nil)
  }

  @Test func keepsTheSessionsOfAMacThatIsAway() async throws {
    let session = Session(agent: .claude, workingDirectory: "/src/app")
    let hosts = Hosts([overview(studio, resources(), [session])])
    let monitor = HostMonitor { await hosts.value }
    await monitor.refresh()
    await hosts.set([
      HostOverview(resources: HostResources(host: studio, isReachable: false, resources: nil))
    ])
    await monitor.refresh()
    #expect(monitor.hosts.first?.resources.isReachable == false)
    #expect(monitor.hosts.first?.sessions == [session])
    await hosts.set([overview(studio, resources(), [])])
    await monitor.refresh()
    #expect(monitor.hosts.first?.sessions == [])
  }

  @Test func keepsTheOpenSessionThroughAFailure() async throws {
    let session = Session(agent: .claude, workingDirectory: "/src/app")
    let hosts = Hosts([overview(studio, resources(), [session])])
    let monitor = HostMonitor { try await hosts.read() }
    let controller = window(for: monitor)
    await monitor.refresh()
    controller.show(monitor.state)
    let table = try table(in: controller)
    table.selectRowIndexes([1], byExtendingSelection: false)
    let split = try #require(controller.contentViewController as? NSSplitViewController)
    let content = try #require(split.splitViewItems.last?.viewController as? ContentViewController)
    let open = try #require(content.current as? SessionViewController)

    await hosts.fail()
    await monitor.refresh()
    controller.show(monitor.state)
    #expect(content.current === open)
    #expect(controller.window?.subtitle == "Can't Reach Hanger")

    await hosts.set([
      HostOverview(resources: HostResources(host: studio, isReachable: false, resources: nil))
    ])
    await monitor.refresh()
    controller.show(monitor.state)
    #expect(content.current === open)
    #expect(table.selectedRow == 1)
    #expect(controller.window?.subtitle == "Claude Code · Working")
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
  private var hosts: [HostOverview]
  private(set) var readCount = 0
  private var fails = false

  init(_ hosts: [HostOverview]) { self.hosts = hosts }

  var value: [HostOverview] {
    readCount += 1
    return hosts
  }

  func set(_ hosts: [HostOverview]) {
    self.hosts = hosts
    fails = false
  }

  func fail() { fails = true }

  func read() throws -> [HostOverview] {
    if fails { throw CancellationError() }
    return hosts
  }
}
