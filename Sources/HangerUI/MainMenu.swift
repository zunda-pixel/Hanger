import AppKit

@MainActor
enum MainMenu {
  static func make() -> NSMenu {
    let main = NSMenu()
    main.addItem(
      submenu("Hanger") {
        $0.addItem(item("About Hanger", #selector(NSApplication.orderFrontStandardAboutPanel(_:))))
        $0.addItem(.separator())
        $0.addItem(item("Hide Hanger", #selector(NSApplication.hide(_:)), "h"))
        let others = item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h")
        others.keyEquivalentModifierMask = [.command, .option]
        $0.addItem(others)
        $0.addItem(item("Show All", #selector(NSApplication.unhideAllApplications(_:))))
        $0.addItem(.separator())
        $0.addItem(item("Quit Hanger", #selector(NSApplication.terminate(_:)), "q"))
      })
    main.addItem(
      submenu("Edit") {
        $0.addItem(item("Copy", #selector(NSText.copy(_:)), "c"))
        $0.addItem(item("Paste", #selector(NSText.paste(_:)), "v"))
        $0.addItem(item("Select All", #selector(NSText.selectAll(_:)), "a"))
      })
    main.addItem(
      submenu("Session") {
        $0.addItem(item("New Session…", #selector(MainWindowController.newSession(_:)), "n"))
        $0.addItem(item("Stop Session…", #selector(MainWindowController.stopSession(_:)), "."))
      })
    main.addItem(
      submenu("View") {
        let sidebar = item(
          "Toggle Sidebar", #selector(NSSplitViewController.toggleSidebar(_:)), "s")
        sidebar.keyEquivalentModifierMask = [.command, .control]
        $0.addItem(sidebar)
      })
    let window = submenu("Window") {
      $0.addItem(item("Close", #selector(NSWindow.performClose(_:)), "w"))
      $0.addItem(item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"))
      $0.addItem(item("Zoom", #selector(NSWindow.performZoom(_:))))
    }
    main.addItem(window)
    NSApplication.shared.windowsMenu = window.submenu
    return main
  }

  private static func submenu(
    _ title: String,
    _ fill: (NSMenu) -> Void
  ) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    let menu = NSMenu(title: title)
    fill(menu)
    item.submenu = menu
    return item
  }

  private static func item(
    _ title: String,
    _ action: Selector,
    _ key: String = ""
  ) -> NSMenuItem {
    NSMenuItem(title: title, action: action, keyEquivalent: key)
  }
}
