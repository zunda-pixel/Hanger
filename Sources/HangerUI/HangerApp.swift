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
  private lazy var window = MainWindowController(monitor: HostMonitor(client: DaemonClient()))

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
