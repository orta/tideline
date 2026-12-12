import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  let model = AppModel()
  private var statusItem: NSStatusItem!
  private var panel: PanelController!
  private var settings: SettingsController!
  private var scour: ScourController!

  func applicationDidFinishLaunching(_ notification: Notification) {
    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    if let button = statusItem.button {
      button.image = NSImage(systemSymbolName: "water.waves", accessibilityDescription: "Tideline")
      button.image?.isTemplate = true
      button.target = self
      button.action = #selector(togglePanel(_:))
    }

    NSApp.mainMenu = MainMenu.make(target: self)
    panel = PanelController(model: model)
    settings = SettingsController(model: model)
    scour = ScourController(model: model)
    model.closePanel = { [weak self] in self?.panel.hide() }
    model.openScour = { [weak self] in
      self?.panel.hide()
      self?.scour.show()
    }
    model.openSettings = { [weak self] in
      self?.panel.hide()
      self?.settings.show()
    }

    // The shortcut (⌃Space unless changed in Settings) opens the panel from anywhere.
    model.togglePanel = { [weak self] in self?.panel.toggle(from: nil) }
    model.registerShortcut()

    Notifications.setUp()
    model.start()
  }

  @objc private func togglePanel(_ sender: Any?) {
    panel.toggle(from: statusItem.button)
  }

  @objc func showSettings(_ sender: Any?) {
    model.openSettings()
  }

  func applicationWillTerminate(_ notification: Notification) {
    model.supervisor.stop()
  }
}

/// A menu bar app shows no menus until one of its windows is active (Settings), but text fields
/// need the Edit menu's key equivalents either way: without it ⌘V can't paste a token.
@MainActor
enum MainMenu {
  static func make(target: AppDelegate) -> NSMenu {
    let main = NSMenu()

    let app = NSMenu(title: "Tideline")
    let settings = NSMenuItem(
      title: "Settings…", action: #selector(AppDelegate.showSettings(_:)), keyEquivalent: ",")
    settings.target = target
    app.addItem(settings)
    app.addItem(.separator())
    app.addItem(
      NSMenuItem(title: "Quit Tideline", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    add(app, to: main)

    let edit = NSMenu(title: "Edit")
    edit.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
    let redo = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
    redo.keyEquivalentModifierMask = [.command, .shift]
    edit.addItem(redo)
    edit.addItem(.separator())
    edit.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
    edit.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
    edit.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
    edit.addItem(
      NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
    add(edit, to: main)

    let window = NSMenu(title: "Window")
    window.addItem(
      NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
    add(window, to: main)
    return main
  }

  private static func add(_ menu: NSMenu, to main: NSMenu) {
    let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
    item.submenu = menu
    main.addItem(item)
  }
}
