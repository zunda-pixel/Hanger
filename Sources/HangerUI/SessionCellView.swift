import AppKit
import HangerCore

final class SessionCellView: NSTableCellView {
  static let identifier = NSUserInterfaceItemIdentifier("session")

  private let icon = NSImageView()
  private let title = NSTextField(labelWithString: "")
  private let status = NSTextField(labelWithString: "")

  init() {
    super.init(frame: .zero)
    identifier = Self.identifier
    unsafe textField = title
    status.font = .preferredFont(forTextStyle: .subheadline)
    status.textColor = .secondaryLabelColor
    for label in [title, status] {
      label.lineBreakMode = .byTruncatingTail
      label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
    icon.setAccessibilityElement(false)
    let labels = NSStackView(views: [title, status])
    labels.orientation = .vertical
    labels.alignment = .leading
    labels.spacing = 1
    let stack = NSStackView(views: [icon, labels])
    stack.spacing = 6
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)
    NSLayoutConstraint.activate([
      icon.widthAnchor.constraint(equalToConstant: 16),
      stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
      stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
      stack.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { nil }

  func show(_ session: SessionSummary) {
    title.stringValue = session.title
    title.textColor = session.state.isAlive ? .labelColor : .secondaryLabelColor
    status.stringValue = session.status
    toolTip = session.directory
    let (symbol, color): (String, NSColor) =
      switch session.state {
      case .running: ("circle.dotted", .secondaryLabelColor)
      case .waitingForInput: ("exclamationmark.bubble.fill", .systemOrange)
      case .exited(0): ("checkmark.circle", .secondaryLabelColor)
      case .exited: ("xmark.circle", .systemRed)
      }
    icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    icon.contentTintColor = color
  }
}
