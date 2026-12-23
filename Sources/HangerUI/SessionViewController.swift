import AppKit
import HangerClient
import HangerCore
import SwiftTerm

final class SessionViewController: NSViewController {
  private static let resetSequence = Data("\u{1B}c".utf8)
  private static let scrollbackLineCount = 10_000

  let id: UUID
  private let client: DaemonClient
  private let terminal = TerminalView(
    frame: .zero, options: TerminalOptions(scrollback: scrollbackLineCount))
  private let message = NSTextField(labelWithString: "")
  private let reconnectButton = NSButton(title: "Reconnect", target: nil, action: nil)
  private let banner = NSStackView()
  private(set) lazy var connection = SessionConnection(to: id, client: client) {
    [weak self] in
    self?.terminal.feed(byteArray: ArraySlice($0))
  } onStatus: { [weak self] in
    self?.show($0)
  }

  init(
    id: UUID,
    client: DaemonClient
  ) {
    self.id = id
    self.client = client
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { nil }

  override func loadView() {
    terminal.terminalDelegate = self
    message.textColor = .secondaryLabelColor
    message.lineBreakMode = .byTruncatingTail
    message.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    reconnectButton.target = self
    reconnectButton.action = #selector(reconnect)
    banner.setViews([message, reconnectButton], in: .leading)
    banner.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)

    let stack = NSStackView(views: [terminal, banner])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 0
    stack.translatesAutoresizingMaskIntoConstraints = false
    view = NSView()
    view.addSubview(stack)
    let guide = view.safeAreaLayoutGuide
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: guide.topAnchor),
      stack.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 6),
      stack.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
      stack.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
      terminal.widthAnchor.constraint(equalTo: stack.widthAnchor),
      banner.widthAnchor.constraint(equalTo: stack.widthAnchor),
    ])
  }

  override func viewDidAppear() {
    super.viewDidAppear()
    connect()
  }

  override func viewWillDisappear() {
    super.viewWillDisappear()
    connection.close()
  }

  func focus() { unsafe view.window?.makeFirstResponder(terminal) }

  func connect() {
    view.layoutSubtreeIfNeeded()
    connection.open(size: size)
  }

  private var size: TerminalSize {
    let dimensions = terminal.terminalDimensions
    return TerminalSize(
      columns: UInt16(clamping: dimensions.cols), rows: UInt16(clamping: dimensions.rows))
  }

  private func show(_ status: SessionConnection.Status) {
    switch status {
    case .connecting:
      message.stringValue = "Connecting…"
    case .attached:
      terminal.feed(byteArray: ArraySlice(Self.resetSequence))
    case .exited(let code):
      message.stringValue = code == 0 ? "The session finished." : "The session exited (\(code))."
    case .disconnected(let reason):
      message.stringValue = reason
    }
    message.toolTip = message.stringValue
    banner.isHidden = status == .attached
    reconnectButton.isHidden = if case .disconnected = status { false } else { true }
  }

  @objc private func reconnect() { connect() }
}

extension SessionViewController: TerminalViewDelegate {
  func sizeChanged(
    source: TerminalView,
    newCols: Int,
    newRows: Int
  ) {
    connection.resize(size)
  }

  func send(
    source: TerminalView,
    data: ArraySlice<UInt8>
  ) {
    connection.send(Data(data))
  }

  func setTerminalTitle(
    source: TerminalView,
    title: String
  ) {}

  func hostCurrentDirectoryUpdate(
    source: TerminalView,
    directory: String?
  ) {}

  func scrolled(
    source: TerminalView,
    position: Double
  ) {}

  func rangeChanged(
    source: TerminalView,
    startY: Int,
    endY: Int
  ) {}

  func progressReport(
    source: TerminalView,
    report: Terminal.ProgressReport
  ) {}

  func notification(
    source: TerminalView,
    title: String,
    body: String
  ) {}
}
