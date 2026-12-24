import AppKit

final class HostDetailViewController: NSViewController {
  private let name = NSTextField(labelWithString: "")
  private let status = NSTextField(wrappingLabelWithString: "")
  private let processor = MeterView()
  private let processorText = NSTextField(labelWithString: "")
  private let memory = MeterView()
  private let memoryText = NSTextField(labelWithString: "")
  private let disk = NSTextField(labelWithString: "")
  private let temperature = NSTextField(labelWithString: "")
  private let grid = NSGridView()

  override func loadView() {
    name.font = .preferredFont(forTextStyle: .title1)
    name.lineBreakMode = .byTruncatingTail
    name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    status.textColor = .secondaryLabelColor
    status.isSelectable = true

    for (title, content) in [
      ("Processor:", [processor, processorText]), ("Memory:", [memory, memoryText]),
      ("Disk:", [disk]), ("Temperature:", [temperature]),
    ] {
      let stack = NSStackView(views: content)
      stack.orientation = .vertical
      stack.alignment = .leading
      stack.spacing = 2
      let label = NSTextField(labelWithString: title)
      label.alignment = .right
      grid.addRow(with: [label, stack])
    }
    grid.column(at: 0).xPlacement = .trailing
    grid.rowAlignment = .firstBaseline
    grid.rowSpacing = 14
    for text in [processorText, memoryText] {
      text.font = .preferredFont(forTextStyle: .subheadline)
      text.textColor = .secondaryLabelColor
    }

    let stack = NSStackView(views: [name, status, grid])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 6
    stack.setCustomSpacing(20, after: status)
    stack.translatesAutoresizingMaskIntoConstraints = false
    view = NSView()
    view.addSubview(stack)
    let guide = view.safeAreaLayoutGuide
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: guide.topAnchor, constant: 20),
      stack.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 24),
      stack.trailingAnchor.constraint(lessThanOrEqualTo: guide.trailingAnchor, constant: -24),
      processor.widthAnchor.constraint(equalToConstant: 260),
      memory.widthAnchor.constraint(equalToConstant: 260),
    ])
  }

  func show(_ host: HostSummary) {
    loadViewIfNeeded()
    show(title: host.name, message: host.status)
    guard let load = host.load else { return }
    grid.isHidden = false
    processor.show(load.processor)
    processorText.stringValue = load.processor.text
    memory.show(load.memory)
    memoryText.stringValue = load.memory.text
    disk.stringValue = load.disk
    temperature.stringValue = load.temperature
    temperature.textColor = load.temperatureLevel.color ?? .labelColor
  }

  func show(
    title: String,
    message: String
  ) {
    loadViewIfNeeded()
    name.stringValue = title
    status.stringValue = message
    grid.isHidden = true
  }
}
