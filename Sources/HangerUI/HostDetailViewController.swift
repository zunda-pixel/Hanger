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
  private let simulators: SimulatorsViewController

  init(simulators: SimulatorsViewController) {
    self.simulators = simulators
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { nil }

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
    addChild(simulators)
    simulators.view.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(simulators.view)
    let guide = view.safeAreaLayoutGuide
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: guide.topAnchor, constant: 20),
      stack.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 24),
      stack.trailingAnchor.constraint(lessThanOrEqualTo: guide.trailingAnchor, constant: -24),
      simulators.view.topAnchor.constraint(equalTo: stack.bottomAnchor, constant: 24),
      simulators.view.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
      simulators.view.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -24),
      simulators.view.bottomAnchor.constraint(lessThanOrEqualTo: guide.bottomAnchor, constant: -20),
      processor.widthAnchor.constraint(equalToConstant: 260),
      memory.widthAnchor.constraint(equalToConstant: 260),
    ])
  }

  func show(
    _ host: HostSummary,
    sessions: [SessionSummary]
  ) {
    loadViewIfNeeded()
    show(name: host.name, message: host.status)
    simulators.view.isHidden = !host.isReachable
    simulators.show(hostID: host.isReachable ? host.id : nil, sessions: sessions)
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
    show(name: title, message: message)
    simulators.view.isHidden = true
    simulators.show(hostID: nil, sessions: [])
  }

  private func show(
    name title: String,
    message: String
  ) {
    name.stringValue = title
    status.stringValue = message
    grid.isHidden = true
  }
}
