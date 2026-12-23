import AppKit
import HangerClient
import HangerCore
import Observation

final class MainWindowController: NSWindowController, NSWindowDelegate {
  private static let stopItem = NSToolbarItem.Identifier("stop")

  private let monitor: HostMonitor
  private let client: DaemonClient
  private let sidebar = SidebarViewController()
  private let content = ContentViewController()
  private let detail = HostDetailViewController()
  private var rows: [SidebarRow] = []
  private var selectedID: SidebarRow.ID?
  private var observation: Task<Void, Never>?

  init(
    monitor: HostMonitor,
    client: DaemonClient
  ) {
    self.monitor = monitor
    self.client = client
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
      self?.showSelection()
    }
    sidebar.onClick = { [weak self] in
      (self?.content.current as? SessionViewController)?.focus()
    }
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

  func windowDidChangeOcclusionState(_ notification: Notification) {
    monitor.isActive = window?.occlusionState.contains(.visible) ?? false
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
      sidebar.show(rows, selecting: selectedID)
      showSelection()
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
      detail.show(host)
      content.show(detail)
    case .session(let session):
      window?.title = session.title
      window?.subtitle = session.status
      if (content.current as? SessionViewController)?.id != session.id {
        content.show(SessionViewController(id: session.id, client: client.on(session.hostID)))
      }
    case nil:
      break
    }
  }

  @objc func stopSession(_ sender: Any?) {
    guard let window, case .session(let session) = selection, session.state.isAlive else { return }
    let alert = NSAlert()
    alert.messageText = "Stop “\(session.title)”?"
    alert.informativeText = "The agent ends now. Its files stay as they are."
    alert.addButton(withTitle: "Stop Session").hasDestructiveAction = true
    alert.addButton(withTitle: "Cancel")
    let client = client.on(session.hostID)
    Task { [monitor] in
      guard await alert.beginSheetModal(for: window) == .alertFirstButtonReturn else { return }
      do {
        _ = try await client.stopSession(session.id)
        await monitor.refresh()
      } catch {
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
    menuItem.action == #selector(stopSession(_:)) ? canStopSession : true
  }

  func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
    item.itemIdentifier == Self.stopItem ? canStopSession : true
  }

  func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    [.toggleSidebar, .sidebarTrackingSeparator, .flexibleSpace, Self.stopItem]
  }

  func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    toolbarDefaultItemIdentifiers(toolbar)
  }

  func toolbar(
    _ toolbar: NSToolbar,
    itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
    willBeInsertedIntoToolbar flag: Bool
  ) -> NSToolbarItem? {
    guard itemIdentifier == Self.stopItem else { return nil }
    let item = NSToolbarItem(itemIdentifier: itemIdentifier)
    item.label = "Stop"
    item.toolTip = "Stop this session"
    item.image = NSImage(systemSymbolName: "stop.circle", accessibilityDescription: "Stop")
    item.target = self
    item.action = #selector(stopSession(_:))
    return item
  }
}
