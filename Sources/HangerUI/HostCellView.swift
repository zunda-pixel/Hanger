import AppKit

final class HostCellView: NSTableCellView {
  static let identifier = NSUserInterfaceItemIdentifier("host")

  private let name = NSTextField(labelWithString: "")
  private let status = NSTextField(labelWithString: "")
  private let processor = MeterView()
  private let memory = MeterView()
  private let meters = NSStackView()

  init() {
    super.init(frame: .zero)
    identifier = Self.identifier
    unsafe textField = name
    name.lineBreakMode = .byTruncatingTail
    status.font = .preferredFont(forTextStyle: .subheadline)
    status.textColor = .secondaryLabelColor
    status.lineBreakMode = .byTruncatingTail
    for label in [name, status] {
      label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
    for (symbol, meter) in [("cpu", processor), ("memorychip", memory)] {
      meter.controlSize = .mini
      let icon = NSImageView()
      icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
      icon.symbolConfiguration = .init(textStyle: .caption1)
      icon.contentTintColor = .secondaryLabelColor
      icon.setAccessibilityElement(false)
      icon.setContentHuggingPriority(.required, for: .horizontal)
      let labeled = NSStackView(views: [icon, meter])
      labeled.spacing = 4
      meters.addArrangedSubview(labeled)
    }
    meters.distribution = .fillEqually

    let stack = NSStackView(views: [name, status, meters])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 3
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
      stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
      stack.centerYAnchor.constraint(equalTo: centerYAnchor),
      meters.widthAnchor.constraint(equalTo: stack.widthAnchor),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { nil }

  func show(_ host: HostSummary) {
    name.stringValue = host.name
    status.stringValue = host.status
    status.toolTip = host.status
    name.textColor = host.load == nil ? .secondaryLabelColor : .labelColor
    meters.isHidden = host.load == nil
    if let load = host.load {
      processor.show(load.processor)
      memory.show(load.memory)
    }
  }
}
