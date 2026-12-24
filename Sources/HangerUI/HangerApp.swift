import AppKit
import HangerClient

@MainActor
public enum HangerApp {
  public static func run() {
    let application = NSApplication.shared
    let delegate = AppDelegate()
    application.delegate = delegate
    application.mainMenu = MainMenu.make()
    withExtendedLifetime(delegate) { application.run() }
  }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  private let client = DaemonClient()
  private lazy var notifier: SystemNotifier = SystemNotifier { [weak self] in
    self?.window.reveal($0)
  }
  private lazy var watcher: SessionWatcher = SessionWatcher(client: client, notifier: notifier)
  private lazy var window: MainWindowController = MainWindowController(
    monitor: HostMonitor(client: client), client: client, watcher: watcher)

  func applicationWillFinishLaunching(_ notification: Notification) {
    watcher.start()
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    window.window?.setFrameAutosaveName("Main")
    window.showWindow(nil)
  }

  func applicationShouldHandleReopen(
    _ sender: NSApplication,
    hasVisibleWindows: Bool
  ) -> Bool {
    if !hasVisibleWindows { window.showWindow(nil) }
    return true
  }
}
