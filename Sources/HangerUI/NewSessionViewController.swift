import AppKit
import HangerCore
import HangerLauncher

final class NewSessionViewController: NSViewController {
  typealias Start =
    @Sendable (
      SessionDraft, _ accept: @Sendable () async -> Bool,
      _ onEvent: @escaping @Sendable (CopyEvent) -> Void
    ) async throws -> StartedSession

  private static let width: CGFloat = 340
  private static let margin: CGFloat = 20

  private(set) var draft: SessionDraft
  private let hosts: [HostSummary]
  private let start: Start
  private let onStart: (StartedSession, SessionDraft, [String]) -> Void
  private let onLeftover: (LeftoverError) -> Void
  private var places: [SessionDraft.Place] = []
  private var starting: Task<Void, Never>?
  private var isCancelled = false

  let agentButton = NSPopUpButton()
  let folderButton = NSButton(title: "Choose…", target: nil, action: nil)
  let placeButton = NSPopUpButton()
  let copyButton = NSButton(checkboxWithTitle: "Work in a new copy", target: nil, action: nil)
  let branchField = NSTextField()
  let startButton = NSButton(title: "Start", target: nil, action: nil)
  let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
  private let folderLabel = NSTextField(labelWithString: "")
  private let explanation = NSTextField(wrappingLabelWithString: "")
  private let message = NSTextField(wrappingLabelWithString: "")
  private let spinner = NSProgressIndicator()

  init(
    draft: SessionDraft,
    hosts: [HostSummary],
    start: @escaping Start,
    onStart: @escaping (StartedSession, SessionDraft, [String]) -> Void,
    onLeftover: @escaping (LeftoverError) -> Void
  ) {
    self.draft = draft
    self.hosts = hosts
    self.start = start
    self.onStart = onStart
    self.onLeftover = onLeftover
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { nil }

  override func loadView() {
    agentButton.addItems(withTitles: AgentKind.allCases.map(\.title))
    fillPlaces()
    for control in [agentButton, placeButton, copyButton] {
      control.target = self
      control.action = #selector(changed)
    }
    folderButton.target = self
    folderButton.action = #selector(chooseFolder)
    startButton.target = self
    startButton.action = #selector(startSession)
    startButton.keyEquivalent = "\r"
    cancelButton.target = self
    cancelButton.action = #selector(cancel)
    cancelButton.keyEquivalent = "\u{1B}"

    folderLabel.lineBreakMode = .byTruncatingHead
    folderLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    folderLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
    branchField.placeholderString = "Named automatically"
    agentButton.setAccessibilityLabel("Agent")
    folderButton.setAccessibilityLabel("Choose Folder")
    placeButton.setAccessibilityLabel("Run on")
    branchField.setAccessibilityLabel("New branch")
    for label in [explanation, message] {
      label.font = .preferredFont(forTextStyle: .subheadline)
      label.isSelectable = false
      label.preferredMaxLayoutWidth = Self.width
    }
    explanation.textColor = .secondaryLabelColor
    message.isSelectable = true
    spinner.style = .spinning
    spinner.controlSize = .small
    spinner.isDisplayedWhenStopped = false

    let folder = NSStackView(views: [folderLabel, folderButton])
    let grid = NSGridView(views: [
      [Self.label("Agent:"), agentButton],
      [Self.label("Folder:"), folder],
      [Self.label("Run on:"), placeButton],
      [NSGridCell.emptyContentView, copyButton],
      [NSGridCell.emptyContentView, explanation],
      [Self.label("New branch:"), branchField],
    ])
    grid.rowAlignment = .firstBaseline
    grid.column(at: 0).xPlacement = .trailing
    grid.row(at: 4).topPadding = -4

    let buttons = NSStackView()
    buttons.setViews([spinner], in: .leading)
    buttons.setViews([cancelButton, startButton], in: .trailing)
    let stack = NSStackView(views: [grid, message, buttons])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 16
    stack.translatesAutoresizingMaskIntoConstraints = false
    view = NSView()
    view.addSubview(stack)
    NSLayoutConstraint.activate([
      folder.widthAnchor.constraint(equalToConstant: Self.width),
      branchField.widthAnchor.constraint(equalToConstant: Self.width),
      message.widthAnchor.constraint(equalTo: grid.widthAnchor),
      buttons.widthAnchor.constraint(equalTo: grid.widthAnchor),
      stack.topAnchor.constraint(equalTo: view.topAnchor, constant: Self.margin),
      stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: Self.margin),
      view.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: Self.margin),
      view.bottomAnchor.constraint(equalTo: stack.bottomAnchor, constant: Self.margin),
    ])
    message.isHidden = true
    update()
  }

  private static func label(_ text: String) -> NSTextField { NSTextField(labelWithString: text) }

  private func fillPlaces() {
    placeButton.autoenablesItems = false
    var choices: [(title: String, place: SessionDraft.Place, isEnabled: Bool)] = hosts.map {
      $0.id == HostSummary.localID
        ? ($0.name, .thisMac, true)
        : (
          $0.isReachable ? $0.name : "\($0.name) (Offline)", .paired(id: $0.id, name: $0.name),
          $0.isReachable
        )
    }
    if choices.count > 1 {
      choices.insert(("The Mac with the Most Room", .automatic, true), at: 0)
    }
    places = choices.map(\.place)
    for choice in choices {
      let item = NSMenuItem(title: choice.title, action: nil, keyEquivalent: "")
      item.isEnabled = choice.isEnabled
      placeButton.menu?.addItem(item)
    }
  }

  func choose(_ folder: URL) {
    draft.folder = folder
    update()
  }

  private func update() {
    agentButton.selectItem(at: AgentKind.allCases.firstIndex(of: draft.agent) ?? 0)
    placeButton.selectItem(at: places.firstIndex(of: draft.place) ?? 0)
    folderLabel.stringValue =
      draft.folder.map { ($0.directoryPath as NSString).abbreviatingWithTildeInPath } ?? "None"
    folderLabel.textColor = draft.folder == nil ? .secondaryLabelColor : .labelColor
    folderLabel.toolTip = draft.folder?.directoryPath
    copyButton.state = draft.usesCopy ? .on : .off
    explanation.stringValue = draft.explanation
    let isIdle = starting == nil
    for control in [agentButton, folderButton, placeButton, copyButton] {
      control.isEnabled = isIdle
    }
    branchField.isEnabled = isIdle && draft.usesCopy
    startButton.isEnabled = isIdle && draft.folder != nil
    isIdle ? spinner.stopAnimation(nil) : spinner.startAnimation(nil)
  }

  private func show(
    _ text: String,
    isError: Bool = false
  ) {
    message.stringValue = text
    message.textColor = isError ? .systemRed : .secondaryLabelColor
    message.isHidden = text.isEmpty
  }

  @objc private func changed() {
    draft.agent = AgentKind.allCases[agentButton.indexOfSelectedItem]
    let place = places[placeButton.indexOfSelectedItem]
    if place == draft.place {
      draft.usesCopy = copyButton.state == .on
    } else {
      draft.place = place
    }
    update()
  }

  @objc private func chooseFolder() {
    guard let window = unsafe view.window else { return }
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.directoryURL = draft.folder
    panel.prompt = "Choose"
    panel.beginSheetModal(for: window) { [weak self] response in
      if response == .OK, let folder = panel.url { self?.choose(folder) }
    }
  }

  @objc private func startSession() {
    guard starting == nil else { return }
    draft.branch = branchField.stringValue
    show("Starting…")
    let (events, continuation) = AsyncStream.makeStream(of: CopyEvent.self)
    starting = Task { [weak self, draft, start, onLeftover] in
      async let result = Self.result {
        defer { continuation.finish() }
        return try await start(draft) {
          await self?.accept() ?? false
        } _: {
          continuation.yield($0)
        }
      }
      var skipped: [String] = []
      for await event in events {
        switch event {
        case .leavingOut(let paths):
          skipped = paths
        case .sending(let repository, let byteCount):
          self?.show("Sending \(repository) (\(byteCount.formatted(.byteCount(style: .file))))…")
        }
      }
      let outcome = await result
      if let self, !isCancelled {
        finish(outcome, skipped: skipped)
      } else if case .failure(let error as LeftoverError) = outcome {
        onLeftover(error)
      }
    }
    update()
  }

  private static func result(
    _ body: @Sendable () async throws -> StartedSession
  ) async -> Result<StartedSession, any Error> {
    do {
      return .success(try await body())
    } catch {
      return .failure(error)
    }
  }

  private func finish(
    _ outcome: Result<StartedSession, any Error>,
    skipped: [String]
  ) {
    starting = nil
    switch outcome {
    case .success(let session):
      close()
      onStart(session, draft, skipped)
    case .failure(let error):
      show("\(error)", isError: true)
      update()
    }
  }

  private func accept() -> Bool {
    if !isCancelled { cancelButton.isEnabled = false }
    return !isCancelled
  }

  @objc private func cancel() {
    isCancelled = true
    starting?.cancel()
    close()
  }

  private func close() {
    if unsafe presentingViewController != nil { dismiss(nil) }
  }
}
