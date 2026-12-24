import Foundation
import HangerCore
import Synchronization
import Testing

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

  private struct Failure: Error {}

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

    await show([id: .running], on: studio, to: watcher)
    #expect(recorder.withdrawn == [.session(id, host: "studio")])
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
    source.set(nil)
    await watcher.refresh()
    await show([id: .waitingForInput], on: studio, to: watcher)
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

  @Test func findsTheSessionANotificationIsAbout() {
    let id = UUID()
    #expect(
      SystemNotifier.row(from: ["session": id.uuidString, "host": "studio"])
        == .session(id, host: "studio"))
    #expect(SystemNotifier.row(from: ["session": "x", "host": "studio"]) == nil)
    #expect(SystemNotifier.row(from: [:]) == nil)
  }
}
