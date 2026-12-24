import AppKit
import HangerCore

enum SidebarRow: Equatable, Identifiable {
  enum ID: Hashable {
    case host(String)
    case session(UUID, host: String)
  }

  case host(HostSummary)
  case session(SessionSummary)

  var id: ID {
    switch self {
    case .host(let host): .host(host.id)
    case .session(let session):
      .session(session.id, host: session.hostID ?? HostSummary.localID)
    }
  }

  static func rows(for hosts: [HostOverview]) -> [SidebarRow] {
    hosts.flatMap { host in
      [.host(HostSummary(host.resources))]
        + (host.sessions ?? []).map { .session(SessionSummary($0, on: host.resources.host)) }
    }
  }

  static func selection(
    of id: ID?,
    in rows: [SidebarRow]
  ) -> Int? {
    if let row = rows.firstIndex(where: { $0.id == id }) { return row }
    if case .session(_, let host) = id, let row = rows.firstIndex(where: { $0.id == .host(host) }) {
      return row
    }
    return rows.isEmpty ? nil : 0
  }
}

final class SidebarViewController: NSViewController {
  private let table = NSTableView()
  private var rows: [SidebarRow] = []
  private var isReloading = false

  var onSelect: (SidebarRow.ID) -> Void = { _ in }
  var onClick: () -> Void = {}

  override func loadView() {
    table.style = .sourceList
    table.headerView = nil
    table.allowsEmptySelection = false
    table.addTableColumn(NSTableColumn(identifier: HostCellView.identifier))
    table.dataSource = self
    table.delegate = self
    table.target = self
    table.action = #selector(clicked)
    table.setAccessibilityLabel("Macs and sessions")

    let scroll = NSScrollView()
    scroll.documentView = table
    scroll.hasVerticalScroller = true
    scroll.drawsBackground = false
    view = scroll
  }

  func show(
    _ new: [SidebarRow],
    selecting selected: SidebarRow.ID?
  ) {
    let old = rows
    rows = new
    if old.map(\.id) == new.map(\.id) {
      for (index, row) in new.enumerated() where row != old[index] {
        if let cell = table.view(atColumn: 0, row: index, makeIfNecessary: false) {
          configure(cell, for: row)
        }
      }
      return
    }
    isReloading = true
    table.reloadData()
    if let row = SidebarRow.selection(of: selected, in: new) {
      table.selectRowIndexes([row], byExtendingSelection: false)
    }
    isReloading = false
    if let selectedID, selectedID != selected { onSelect(selectedID) }
  }

  func select(_ id: SidebarRow.ID) -> Bool {
    guard let row = rows.firstIndex(where: { $0.id == id }) else { return false }
    table.selectRowIndexes([row], byExtendingSelection: false)
    table.scrollRowToVisible(row)
    return true
  }

  private var selectedID: SidebarRow.ID? {
    rows.indices.contains(table.selectedRow) ? rows[table.selectedRow].id : nil
  }

  private func configure(
    _ cell: NSView,
    for row: SidebarRow
  ) {
    switch row {
    case .host(let host): (cell as? HostCellView)?.show(host)
    case .session(let session): (cell as? SessionCellView)?.show(session)
    }
  }

  @objc private func clicked() {
    if rows.indices.contains(table.clickedRow) { onClick() }
  }
}

extension SidebarViewController: NSTableViewDataSource, NSTableViewDelegate {
  func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

  func tableView(
    _ tableView: NSTableView,
    heightOfRow row: Int
  ) -> CGFloat {
    switch rows[row] {
    case .host: 60
    case .session: 40
    }
  }

  func tableView(
    _ tableView: NSTableView,
    viewFor tableColumn: NSTableColumn?,
    row: Int
  ) -> NSView? {
    let cell: NSView
    switch rows[row] {
    case .host:
      cell =
        tableView.makeView(withIdentifier: HostCellView.identifier, owner: nil) ?? HostCellView()
    case .session:
      cell =
        tableView.makeView(withIdentifier: SessionCellView.identifier, owner: nil)
        ?? SessionCellView()
    }
    configure(cell, for: rows[row])
    return cell
  }

  func tableViewSelectionDidChange(_ notification: Notification) {
    if !isReloading, let selectedID { onSelect(selectedID) }
  }
}
