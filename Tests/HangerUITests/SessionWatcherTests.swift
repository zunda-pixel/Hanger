import AppKit
import HangerClient
import HangerCore
import Synchronization
import Testing
import UserNotifications

@testable import HangerUI

@MainActor
@Suite struct SessionWatcherTests {
  private final class Recorder: SessionNotifier {
    private(set) var prepareCount = 0
    private(set) var titles: [String] = []
    private(set) var bodies: [String] = []
    private(set) var withdrawn: [SidebarRow.ID] = []

    func prepare() { prepareCount += 1 }

    func post(_ notice: SessionNotice) {
      titles.append(notice.title)
      bodies.append(notice.body)
    }

    func withdraw(_ row: SidebarRow.ID) { withdrawn.append(row) }
  }

  private struct Failure: Error, CustomStringConvertible { let description = "No answer." }

  private final class Source: Sendable {
    private let hosts = Mutex<[HostSessions]?>([])

    func set(_ hosts: [HostSessions]?) { self.hosts.withLock { $0 = hosts } }

    func read() throws -> [HostSessions] {
      guard let hosts = hosts.withLock({ $0 }) else { throw Failure() }
      return hosts
    }
  }

  private let studio = PairedHost(
    id: "studio", name: "Mac Studio", address: HostAddress(name: "127.0.0.1"))
  private let recorder = Recorder()
  private let source = Source()

  private func watcher() -> SessionWatcher {
    SessionWatcher(notifier: recorder) { [source] in try source.read() }
  }

  private func session(
    _ id: UUID,
    _ state: SessionState
  ) -> Session {
    Session(
      id: id, agent: .claude, workingDirectory: "/src/app", createdAt: .distantPast, state: state)
  }

  private func show(
    _ states: [UUID: SessionState],
    on host: PairedHost? = nil,
    to watcher: SessionWatcher
  ) async {
    source.set([HostSessions(host: host, sessions: states.map { session($0, $1) })])
    await watcher.refresh()
  }

  @Test func tellsWhenASessionWaitsOrEnds() async {
    let (id, watcher) = (UUID(), watcher())
    await show([id: .running], on: studio, to: watcher)
    #expect(recorder.titles.isEmpty)
    await show([id: .waitingForInput], on: studio, to: watcher)
    await show([id: .waitingForInput], on: studio, to: watcher)
    #expect(recorder.titles == ["app is waiting for you"])
    #expect(recorder.bodies == ["Claude Code on Mac Studio"])

    let count = recorder.withdrawn.count
    await show([id: .running], on: studio, to: watcher)
    #expect(recorder.withdrawn.dropFirst(count) == [.session(id, host: "studio")])
    await show([id: .exited(code: 0)], on: studio, to: watcher)
    #expect(recorder.titles.last == "app finished")
    #expect(recorder.prepareCount == 1)
  }

  @Test func staysQuietAboutWhatHappenedBeforeItStarted() async {
    let (old, new, watcher) = (UUID(), UUID(), watcher())
    await show([old: .waitingForInput], to: watcher)
    #expect(recorder.titles.isEmpty)
    // A session that started and failed between two looks is still news.
    await show([old: .waitingForInput, new: .exited(code: 3)], to: watcher)
    #expect(recorder.titles == ["app exited (3)"])
  }

  @Test func doesNotRepeatItselfAfterAMacWasAway() async {
    let (id, watcher) = (UUID(), watcher())
    await show([id: .running], on: studio, to: watcher)
    await show([id: .waitingForInput], on: studio, to: watcher)
    source.set([HostSessions(host: studio, sessions: nil)])
    await watcher.refresh()
    #expect(watcher.problem == nil)
    source.set(nil)
    await watcher.refresh()
    // Nobody may be looking at the window, so the reason has to be on record.
    #expect(watcher.problem == "No answer.")
    await show([id: .waitingForInput], on: studio, to: watcher)
    #expect(watcher.problem == nil)
    #expect(recorder.titles.count == 1)
    await show([id: .exited(code: 0)], on: studio, to: watcher)
    #expect(recorder.titles.count == 2)
  }

  @Test func staysQuietAboutTheSessionBeingViewed() async {
    let (viewed, other, watcher) = (UUID(), UUID(), watcher())
    watcher.isViewing = { $0 == .session(viewed, host: "local") }
    await show([viewed: .running, other: .running], to: watcher)
    await show([viewed: .waitingForInput, other: .running], to: watcher)
    #expect(recorder.titles.isEmpty)
    await show([viewed: .waitingForInput, other: .waitingForInput], to: watcher)
    #expect(recorder.titles.count == 1)
  }

  @Test func staysQuietAboutASessionTheUserStopped() async {
    let (stopped, kept, watcher) = (UUID(), UUID(), watcher())
    await show([stopped: .running, kept: .running], to: watcher)
    watcher.expectEnd(of: stopped)
    watcher.expectEnd(of: kept)
    // Stopping this one failed, so its end is news again.
    watcher.forgetExpectedEnd(of: kept)
    await show([stopped: .exited(code: 129), kept: .running], to: watcher)
    #expect(recorder.titles.isEmpty)
    await show([stopped: .exited(code: 129), kept: .exited(code: 1)], to: watcher)
    #expect(recorder.titles == ["app exited (1)"])
  }

  @Test func takesBackWhatNoLongerWaits() async {
    let (id, other, first) = (UUID(), UUID(), watcher())
    await show([id: .running], on: studio, to: first)
    await show([id: .waitingForInput], on: studio, to: first)
    // The Mac is no longer paired.
    var count = recorder.withdrawn.count
    source.set([])
    await first.refresh()
    #expect(recorder.withdrawn.dropFirst(count) == [.session(id, host: "studio")])
    // The app was closed in the meantime, and the notification is from then.
    count = recorder.withdrawn.count
    await show([id: .running, other: .waitingForInput], to: watcher())
    #expect(recorder.withdrawn.dropFirst(count) == [.session(id, host: "local")])
  }

  @Test func openingASessionTakesItsNotificationBack() async throws {
    let watcher = watcher()
    let session = session(UUID(), .waitingForInput)
    let row = SidebarRow.ID.session(session.id, host: "local")
    let resources = ResourceSnapshot(
      coreCount: 10, processorUsage: 0, memoryByteCount: 1, availableMemoryByteCount: 1,
      memoryPressure: .normal, thermalPressure: .nominal, availableDiskByteCount: 1)
    let host = HostOverview(
      resources: HostResources(host: nil, resources: resources), sessions: [session])
    let client = DaemonClient(paths: HangerPaths(root: URL(filePath: "/tmp/none")))
    let controller = MainWindowController(
      monitor: HostMonitor { [host] }, client: client, watcher: watcher)
    controller.show(.loaded([host]))
    #expect(recorder.withdrawn.isEmpty)
    let split = try #require(controller.contentViewController as? NSSplitViewController)
    let sidebar = try #require(
      split.splitViewItems.first?.viewController as? SidebarViewController)
    #expect(sidebar.select(row))
    #expect(recorder.withdrawn == [row])
    controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
    #expect(recorder.withdrawn == [row, row])
  }

  private final class Center: NoticeCenter {
    private struct State {
      var log: [String] = []
      var answer: CheckedContinuation<Void, Never>?
    }

    private let state = Mutex(State())

    var log: [String] { state.withLock(\.log) }
    var isAsking: Bool { state.withLock { $0.answer != nil } }

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
      state.withLock { $0.log.append("ask") }
      await withCheckedContinuation { answer in state.withLock { $0.answer = answer } }
      state.withLock { $0.log.append("allowed") }
      return true
    }

    func allow() { state.withLock { $0.answer }?.resume() }

    func add(_ request: UNNotificationRequest) async throws {
      let title = request.content.title
      state.withLock { $0.log.append(title) }
    }

    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {}
  }

  @Test func waitsForPermissionBeforeNotifying() async throws {
    let center = Center()
    let notifier = SystemNotifier(center: center) { _ in }
    let (old, new) = (session(UUID(), .waitingForInput), session(UUID(), .exited(code: 1)))
    notifier.post(try #require(SessionNotice(old, on: nil)))
    notifier.post(try #require(SessionNotice(new, on: nil)))
    let deadline = ContinuousClock.now + .seconds(5)
    while !center.isAsking, .now < deadline { try await Task.sleep(for: .milliseconds(1)) }
    try await Task.sleep(for: .milliseconds(50))
    #expect(center.log == ["ask"])
    // The user answered in the terminal before answering the question about notifications.
    notifier.withdraw(.session(old.id, host: "local"))
    center.allow()
    while center.log.count < 3, .now < deadline {
      try await Task.sleep(for: .milliseconds(1))
    }
    try await Task.sleep(for: .milliseconds(50))
    #expect(center.log == ["ask", "allowed", "app exited (1)"])
  }

  @Test func findsTheSessionANotificationIsAbout() {
    let id = UUID()
    #expect(
      SystemNotifier.row(from: ["session": id.uuidString, "host": "studio"])
        == .session(id, host: "studio"))
    #expect(SystemNotifier.row(from: ["session": "x", "host": "studio"]) == nil)
    #expect(SystemNotifier.row(from: [:]) == nil)
  }
}
