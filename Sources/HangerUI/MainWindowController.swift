import AppKit
import HangerClient
import HangerCore
import HangerLauncher
import Observation

final class MainWindowController: NSWindowController, NSWindowDelegate {
  private static let newItem = NSToolbarItem.Identifier("new")
  private static let stopItem = NSToolbarItem.Identifier("stop")

  private let monitor: HostMonitor
  private let client: DaemonClient
  private let watcher: SessionWatcher?
  private let sidebar = SidebarViewController()
  private let content = ContentViewController()
  private let simulators: SimulatorsViewController
  private let detail: HostDetailViewController
  private var rows: [SidebarRow] = []
  private var selectedID: SidebarRow.ID?
  private var awaitedID: SidebarRow.ID?
  private var lastDraft = SessionDraft()
  private var observation: Task<Void, Never>?

  init(
    monitor: HostMonitor,
    client: DaemonClient,
    watcher: SessionWatcher? = nil
  ) {
    self.monitor = monitor
    self.watcher = watcher
    self.client = client
    simulators = SimulatorsViewController {
      try await client.on($0 == HostSummary.localID ? nil : $0).simulators()
    }
    detail = HostDetailViewController(simulators: simulators)
    let split = NSSplitViewController()
    let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
    sidebarItem.minimumThickness = 200
    split.addSplitViewItem(sidebarItem)
    let contentItem = NSSplitViewItem(viewController: content)
    contentItem.minimumThickness = 420
    split.addSplitViewItem(contentItem)

    let window = NSWindow(contentViewController: split)
    window.styleMask.insert(.fullSizeContentView)
    window.title = "Hanger"
    window.setContentSize(NSSize(width: 960, height: 600))
    window.center()
    super.init(window: window)
    window.delegate = self
    let toolbar = NSToolbar(identifier: "main")
    toolbar.delegate = self
    toolbar.displayMode = .iconOnly
    window.toolbar = toolbar

    sidebar.onSelect = { [weak self] id in
      self?.selectedID = id
      self?.awaitedID = nil
      self?.showSelection()
    }
    sidebar.onClick = { [weak self] in
      (self?.content.current as? SessionViewController)?.focus()
    }
    watcher?.isViewing = { [weak self] in self?.isViewing($0) ?? false }
    show(monitor.state)
    observation = Task { [weak self, monitor] in
      for await state in Observations({ monitor.state }) {
        self?.show(state)
      }
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { nil }

  isolated deinit {
    observation?.cancel()
    monitor.isActive = false
  }

  func windowDidBecomeKey(_ notification: Notification) {
    if let selectedID, content.current is SessionViewController { watcher?.viewed(selectedID) }
  }

  func windowDidChangeOcclusionState(_ notification: Notification) {
    let isVisible = window?.occlusionState.contains(.visible) ?? false
    monitor.isActive = isVisible
    simulators.isWindowVisible = isVisible
  }

  func show(_ state: HostMonitor.State) {
    sidebar.loadViewIfNeeded()
    switch state {
    case .loading:
      show(title: "Looking for Macs…", message: "")
    case .failed where content.current is SessionViewController:
      window?.subtitle = "Can't Reach Hanger"
    case .failed(let message):
      show(title: "Can't Reach Hanger", message: message)
    case .loaded(let hosts):
      rows = SidebarRow.rows(for: hosts)
      let awaited = awaitedID
      sidebar.show(rows, selecting: selectedID)
      showSelection()
      if let awaited { openWhenListed(awaited) }
    }
    window?.toolbar?.validateVisibleItems()
  }

  private func show(
    title: String,
    message: String
  ) {
    rows = []
    sidebar.show([], selecting: selectedID)
    window?.title = "Hanger"
    window?.subtitle = ""
    detail.show(title: title, message: message)
    content.show(detail)
  }

  private var selection: SidebarRow? { rows.first { $0.id == selectedID } }

  private func showSelection() {
    switch selection {
    case .host(let host):
      window?.title = "Hanger"
      window?.subtitle = ""
      let sessions = rows.compactMap { if case .session(let session) = $0 { session } else { nil } }
      detail.show(
        host, sessions: sessions.filter { ($0.hostID ?? HostSummary.localID) == host.id })
      content.show(detail)
    case .session(let session):
      window?.title = session.title
      window?.subtitle = session.status
      if (content.current as? SessionViewController)?.id != session.id {
        content.show(SessionViewController(id: session.id, client: client.on(session.hostID)))
        if let selectedID { watcher?.viewed(selectedID) }
      }
    case nil:
      break
    }
  }

  private var canStartSession: Bool {
    if case .loaded = monitor.state { true } else { false }
  }

  private var selectedPlace: SessionDraft.Place {
    let id =
      switch selection {
      case .host(let host): host.id
      case .session(let session): session.hostID
      case nil: nil as String?
      }
    let host = monitor.hosts.first { $0.resources.isReachable && $0.resources.host?.id == id }
    return host?.resources.host.map { .paired(id: $0.id, name: $0.name) } ?? .thisMac
  }

  @objc func newSession(_ sender: Any?) {
    guard canStartSession, let contentViewController, window?.attachedSheet == nil else { return }
    var draft = SessionDraft()
    draft.agent = lastDraft.agent
    draft.folder = lastDraft.folder
    draft.place = selectedPlace
    contentViewController.presentAsSheet(
      NewSessionViewController(
        draft: draft, hosts: monitor.hosts.map { HostSummary($0.resources) },
        start: { [client] in try await $0.start(on: client, accept: $1, onEvent: $2) },
        onStart: { [weak self] session, draft, skipped in
          self?.lastDraft = draft
          Task.immediate { [weak self] in await self?.open(session, skipped: skipped) }
        },
        onLeftover: { [weak self] error in
          guard let window = self?.window else { return }
          let alert = NSAlert()
          alert.alertStyle = .warning
          alert.messageText = "Something was left behind after cancelling."
          alert.informativeText = error.description
          alert.beginSheetModal(for: window)
        }))
  }

  func open(
    _ session: StartedSession,
    skipped: [String] = []
  ) async {
    window?.makeFirstResponder(nil)
    awaitedID = .session(session.id, host: session.hostID ?? HostSummary.localID)
    await monitor.refresh()
    show(monitor.state)
    guard !skipped.isEmpty, let window else { return }
    let alert = NSAlert()
    alert.messageText = "Some folders were not copied."
    alert.informativeText =
      "Git tracks them separately: \(skipped.formatted(.list(type: .and)))."
    await alert.beginSheetModal(for: window)
  }

  func reveal(_ id: SidebarRow.ID) {
    showWindow(nil)
    NSApplication.shared.activate()
    openWhenListed(id)
  }

  private func isViewing(_ id: SidebarRow.ID) -> Bool {
    NSApplication.shared.isActive && window?.isKeyWindow == true && selectedID == id
      && content.current is SessionViewController
  }

  private func openWhenListed(_ id: SidebarRow.ID) {
    awaitedID = id
    guard sidebar.select(id) else { return }
    awaitedID = nil
    (content.current as? SessionViewController)?.focus()
  }

  @objc func stopSession(_ sender: Any?) {
    guard let window, case .session(let session) = selection, session.state.isAlive else { return }
    let alert = NSAlert()
    alert.messageText = "Stop “\(session.title)”?"
    alert.informativeText = "The agent ends now. Its files stay as they are."
    alert.addButton(withTitle: "Stop Session").hasDestructiveAction = true
    alert.addButton(withTitle: "Cancel")
    let client = client.on(session.hostID)
    Task { [monitor, watcher] in
      guard await alert.beginSheetModal(for: window) == .alertFirstButtonReturn else { return }
      watcher?.expectEnd(of: session.id)
      do {
        _ = try await client.stopSession(session.id)
        await monitor.refresh()
      } catch {
        watcher?.forgetExpectedEnd(of: session.id)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "“\(session.title)” could not be stopped."
        alert.informativeText = "\(error)"
        await alert.beginSheetModal(for: window)
      }
    }
  }

  private var canStopSession: Bool {
    if case .session(let session) = selection { session.state.isAlive } else { false }
  }
}

extension MainWindowController: NSMenuItemValidation, NSToolbarItemValidation, NSToolbarDelegate {
  func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    switch menuItem.action {
    case #selector(newSession(_:)): canStartSession
    case #selector(stopSession(_:)): canStopSession
    default: true
    }
  }

  func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
    switch item.itemIdentifier {
    case Self.newItem: canStartSession
    case Self.stopItem: canStopSession
    default: true
    }
  }

  func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    [.toggleSidebar, .sidebarTrackingSeparator, .flexibleSpace, Self.stopItem, Self.newItem]
  }

  func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    toolbarDefaultItemIdentifiers(toolbar)
  }

  func toolbar(
    _ toolbar: NSToolbar,
    itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
    willBeInsertedIntoToolbar flag: Bool
  ) -> NSToolbarItem? {
    let item = NSToolbarItem(itemIdentifier: itemIdentifier)
    item.target = self
    switch itemIdentifier {
    case Self.newItem:
      item.label = "New Session"
      item.toolTip = "Start a new session"
      item.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New Session")
      item.action = #selector(newSession(_:))
    case Self.stopItem:
      item.label = "Stop"
      item.toolTip = "Stop this session"
      item.image = NSImage(systemSymbolName: "stop.circle", accessibilityDescription: "Stop")
      item.action = #selector(stopSession(_:))
    default: return nil
    }
    return item
  }
}
