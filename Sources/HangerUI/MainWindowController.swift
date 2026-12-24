import AppKit
import HangerCore
import Observation

final class MainWindowController: NSWindowController, NSWindowDelegate {
  private let monitor: HostMonitor
  private let list = HostListViewController()
  private let detail = HostDetailViewController()
  private var selectedID: String?
  private var observation: Task<Void, Never>?

  init(monitor: HostMonitor) {
    self.monitor = monitor
    let split = NSSplitViewController()
    let sidebar = NSSplitViewItem(sidebarWithViewController: list)
    sidebar.minimumThickness = 200
    split.addSplitViewItem(sidebar)
    let content = NSSplitViewItem(viewController: detail)
    content.minimumThickness = 420
    split.addSplitViewItem(content)

    let window = NSWindow(contentViewController: split)
    window.styleMask.insert(.fullSizeContentView)
    window.title = "Hanger"
    window.toolbar = NSToolbar()
    window.setContentSize(NSSize(width: 820, height: 520))
    window.center()
    super.init(window: window)
    window.delegate = self

    list.onSelect = { [weak self] id in
      self?.selectedID = id
      self?.showSelection()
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
    list.loadViewIfNeeded()
    switch state {
    case .loading:
      list.show([], selecting: selectedID)
      detail.show(title: "Looking for Macs…", message: "")
    case .failed(let message):
      list.show([], selecting: selectedID)
      detail.show(title: "Can't Reach Hanger", message: message)
    case .loaded(let hosts):
      list.show(hosts.map(HostSummary.init), selecting: selectedID)
      showSelection()
    }
  }

  private func showSelection() {
    let selected = monitor.hosts.map(HostSummary.init).first { $0.id == selectedID }
    if let selected { detail.show(selected) }
  }
}
