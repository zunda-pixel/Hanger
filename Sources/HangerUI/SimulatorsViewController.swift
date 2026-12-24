import AppKit
import HangerClient
import HangerCore

final class SimulatorsViewController: NSViewController {
  typealias Load = @Sendable (_ hostID: String) async throws -> SimulatorOverview

  private enum Column: String, CaseIterable {
    case name = "Simulator"
    case runtime = "Runtime"
    case use = "Used By"

    var identifier: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier(rawValue) }

    var width: CGFloat {
      switch self {
      case .name: 190
      case .runtime: 90
      case .use: 220
      }
    }
  }

  private static let unlimitedHeight: CGFloat = 10_000

  private let interval: Duration
  private let load: Load
  private let table = NSTableView()
  private let scroll = NSScrollView()
  private let message = NSTextField(wrappingLabelWithString: "")
  private var hostID: String?
  private var sessions: [SessionSummary] = []
  private var overview: SimulatorOverview?
  private var problem: String?
  private var isShown = false
  var isWindowVisible = false {
    didSet { if isWindowVisible != oldValue { poll() } }
  }
  private var polling: Task<Void, Never>?
  private(set) var rows: [SimulatorRow] = []

  init(
    interval: Duration = .seconds(5),
    load: @escaping Load
  ) {
    self.interval = interval
    self.load = load
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { nil }

  isolated deinit { polling?.cancel() }

  override func loadView() {
    let title = NSTextField(labelWithString: "Simulators")
    title.font = .preferredFont(forTextStyle: .headline)
    message.textColor = .secondaryLabelColor
    message.isSelectable = true
    message.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    for column in Column.allCases {
      let tableColumn = NSTableColumn(identifier: column.identifier)
      tableColumn.title = column.rawValue
      tableColumn.width = column.width
      table.addTableColumn(tableColumn)
    }
    table.usesAlternatingRowBackgroundColors = true
    table.allowsMultipleSelection = false
    table.dataSource = self
    table.delegate = self
    table.setAccessibilityLabel("Simulators")
    scroll.documentView = table
    scroll.hasVerticalScroller = true
    scroll.hasHorizontalScroller = true
    scroll.autohidesScrollers = true
    scroll.borderType = .bezelBorder

    let stack = NSStackView(views: [title, message, scroll])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 6
    let fill = scroll.heightAnchor.constraint(equalToConstant: Self.unlimitedHeight)
    fill.priority = .fittingSizeCompression
    NSLayoutConstraint.activate([
      fill,
      scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
      scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 80),
      message.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
    ])
    view = stack
    update()
  }

  override func viewWillAppear() {
    super.viewWillAppear()
    isShown = true
    poll()
  }

  override func viewDidDisappear() {
    super.viewDidDisappear()
    isShown = false
    poll()
  }

  func show(
    hostID new: String?,
    sessions newSessions: [SessionSummary]
  ) {
    let isSameHost = new == hostID
    guard !isSameHost || newSessions != sessions else { return }
    sessions = newSessions
    if !isSameHost {
      hostID = new
      overview = nil
      problem = nil
      poll()
    }
    update()
  }

  func refresh() async {
    guard let hostID else { return }
    let result: Result<SimulatorOverview, any Error>
    do {
      result = .success(try await load(hostID))
    } catch {
      result = .failure(error)
    }
    guard !Task.isCancelled, hostID == self.hostID else { return }
    switch result {
    case .success(let new):
      overview = new
      problem = nil
    case .failure(DaemonClientError.rejected(Response.unavailableToPeers)):
      problem = "Update Hanger on that Mac to see its simulators."
    case .failure(let error):
      problem = "\(error)"
    }
    update()
  }

  private func poll() {
    polling?.cancel()
    polling = nil
    guard isShown, isWindowVisible, hostID != nil else { return }
    polling = Task { [weak self, interval] in
      while !Task.isCancelled {
        await self?.refresh()
        try? await Task.sleep(for: interval)
      }
    }
  }

  private func update() {
    let new = overview.map { SimulatorRow.rows(for: $0, sessions: sessions) } ?? []
    if new != rows {
      rows = new
      table.reloadData()
    }
    message.stringValue =
      problem ?? (overview == nil ? "Looking for simulators…" : "This Mac has no simulators.")
    message.isHidden = problem == nil && !rows.isEmpty
    scroll.isHidden = rows.isEmpty
  }
}

extension SimulatorsViewController: NSTableViewDataSource, NSTableViewDelegate {
  func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

  func tableView(
    _ tableView: NSTableView,
    viewFor tableColumn: NSTableColumn?,
    row: Int
  ) -> NSView? {
    guard let column = tableColumn.flatMap({ Column(rawValue: $0.identifier.rawValue) }) else {
      return nil
    }
    let label =
      tableView.makeView(withIdentifier: column.identifier, owner: nil) as? NSTextField
      ?? NSTextField(labelWithString: "")
    label.identifier = column.identifier
    label.lineBreakMode = .byTruncatingTail
    let simulator = rows[row]
    label.stringValue =
      switch column {
      case .name: simulator.name
      case .runtime: simulator.runtime
      case .use: simulator.use
      }
    label.toolTip = column == .name ? simulator.detail : label.stringValue
    label.textColor =
      switch simulator.kind {
      case .waiting: column == .use ? .systemOrange : .labelColor
      case .used: .labelColor
      case .free: .secondaryLabelColor
      }
    return label
  }
}
