import AppKit

final class ContentViewController: NSViewController {
  private(set) var current: NSViewController?

  override func loadView() { view = NSView() }

  func show(_ child: NSViewController) {
    guard child !== current else { return }
    loadViewIfNeeded()
    current?.view.removeFromSuperview()
    current?.removeFromParent()
    current = child
    addChild(child)
    child.view.frame = view.bounds
    child.view.autoresizingMask = [.width, .height]
    view.addSubview(child.view)
  }
}
