import AppKit

final class HostListViewController: NSViewController {
  private let table = NSTableView()
  private var hosts: [HostSummary] = []
  private var isReloading = false

  var onSelect: (String) -> Void = { _ in }

  override func loadView() {
    table.style = .sourceList
    table.headerView = nil
    table.rowHeight = 60
    table.allowsEmptySelection = false
    table.addTableColumn(NSTableColumn(identifier: HostCellView.identifier))
    table.dataSource = self
    table.delegate = self
    table.setAccessibilityLabel("Macs")

    let scroll = NSScrollView()
    scroll.documentView = table
    scroll.hasVerticalScroller = true
    scroll.drawsBackground = false
    view = scroll
  }

  func show(
    _ new: [HostSummary],
    selecting selected: String?
  ) {
    let old = hosts
    hosts = new
    if old.map(\.id) == new.map(\.id) {
      for (row, host) in new.enumerated() where host != old[row] {
        let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? HostCellView
        cell?.show(host)
      }
      return
    }
    isReloading = true
    table.reloadData()
    if !new.isEmpty {
      let row = new.firstIndex { $0.id == selected } ?? 0
      table.selectRowIndexes([row], byExtendingSelection: false)
    }
    isReloading = false
    if let selectedID, selectedID != selected { onSelect(selectedID) }
  }

  private var selectedID: String? {
    hosts.indices.contains(table.selectedRow) ? hosts[table.selectedRow].id : nil
  }
}

extension HostListViewController: NSTableViewDataSource, NSTableViewDelegate {
  func numberOfRows(in tableView: NSTableView) -> Int { hosts.count }

  func tableView(
    _ tableView: NSTableView,
    viewFor tableColumn: NSTableColumn?,
    row: Int
  ) -> NSView? {
    let reused = tableView.makeView(withIdentifier: HostCellView.identifier, owner: nil)
    let cell = reused as? HostCellView ?? HostCellView()
    cell.show(hosts[row])
    return cell
  }

  func tableViewSelectionDidChange(_ notification: Notification) {
    if !isReloading, let selectedID { onSelect(selectedID) }
  }
}
