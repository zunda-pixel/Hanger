import AppKit

final class MeterView: NSLevelIndicator {
  init() {
    super.init(frame: .zero)
    levelIndicatorStyle = .continuousCapacity
    minValue = 0
    maxValue = 1
    isEditable = false
    translatesAutoresizingMaskIntoConstraints = false
    setContentHuggingPriority(.defaultLow, for: .horizontal)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { nil }

  func show(_ meter: HostSummary.Meter) {
    doubleValue = meter.value
    fillColor = meter.level.color ?? .systemBlue
    toolTip = "\(meter.title): \(meter.text)"
    setAccessibilityLabel(meter.title)
    setAccessibilityValueDescription(meter.text)
  }
}

extension HostSummary.Level {
  var color: NSColor? {
    switch self {
    case .normal: nil
    case .warning: .systemOrange
    case .critical: .systemRed
    }
  }
}
