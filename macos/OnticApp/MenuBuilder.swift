import AppKit

/// The menu bar. Undo and Redo ask the drawer first. Other edits and
/// text undo use the responder chain. Ontic owns Cmd+K (the palette) and
/// Cmd+Left/Cmd+Right (cursor motion in the composer), so no item binds them.
@MainActor
enum MenuBuilder {
  private static let undo = item("Undo", Selector(("undo:")), key: "z")
  private static let redo = item("Redo", Selector(("redo:")), key: "z", modifiers: [.command, .shift])

  private static let annotate = item(
    "Annotate Page", #selector(MainWindowController.snapPage(_:)), key: Core.annotateKey.key,
    modifiers: [.command, .shift])

  /// The owner can change this key on the page, which then says which one it is.
  static func setAnnotateKey(_ key: Core.MenuKey) {
    var modifiers: NSEvent.ModifierFlags = [.command]
    if key.shift { modifiers.insert(.shift) }
    if key.option { modifiers.insert(.option) }
    annotate.keyEquivalent = key.key
    annotate.keyEquivalentModifierMask = modifiers
  }

  // AppKit disables actions targeting the parent of a modal sheet. Give
  // the sheet the standard selectors so its field editor validates them.
  static func routeEditsToPage(_ active: Bool) {
    undo.action = active ? #selector(MainWindowController.undoEdit(_:)) : Selector(("undo:"))
    redo.action = active ? #selector(MainWindowController.redoEdit(_:)) : Selector(("redo:"))
  }

  static func build() -> NSMenu {
    let main = NSMenu()

    main.addItem(
      submenu(
        "Ontic",
        [
          item(
            "About Ontic", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), key: ""),
          .separator(),
          item("Hide Ontic", #selector(NSApplication.hide(_:)), key: "h"),
          item(
            "Hide Others", #selector(NSApplication.hideOtherApplications(_:)), key: "h",
            modifiers: [.command, .option]),
          item("Show All", #selector(NSApplication.unhideAllApplications(_:)), key: ""),
          .separator(),
          item("Quit Ontic", #selector(NSApplication.terminate(_:)), key: "q"),
        ]))

    main.addItem(
      submenu(
        "File",
        [
          item(
            "Copy Current URL", #selector(MainWindowController.copyPageURL(_:)), key: "c",
            modifiers: [.command, .shift]),
          hidden(item("Copy Current URL", #selector(MainWindowController.copyPageURL(_:)), key: "l")),
          .separator(),
          item("Close Window", #selector(NSWindow.performClose(_:)), key: "w"),
        ]))

    main.addItem(
      submenu(
        "Edit",
        [
          undo, redo,
          .separator(),
          item("Cut", #selector(NSText.cut(_:)), key: "x"),
          item("Copy", #selector(NSText.copy(_:)), key: "c"),
          item("Paste", #selector(NSText.paste(_:)), key: "v"),
          item(
            "Paste and Match Style", #selector(NSTextView.pasteAsPlainText(_:)), key: "v",
            modifiers: [.command, .option, .shift]),
          item("Delete", #selector(NSText.delete(_:)), key: ""),
          item("Select All", #selector(NSText.selectAll(_:)), key: "a"),
        ]))

    main.addItem(
      submenu(
        "View",
        [
          item("Reload Page", #selector(MainWindowController.reloadPage(_:)), key: "r"),
          .separator(),
          annotate,
          item(
            "Comment on a Part", #selector(MainWindowController.commentOnPart(_:)), key: ""),
          .separator(),
          item("Actual Size", #selector(MainWindowController.actualSize(_:)), key: "0"),
          item("Zoom In", #selector(MainWindowController.zoomIn(_:)), key: "="),
          hidden(item("Zoom In", #selector(MainWindowController.zoomIn(_:)), key: "+")),
          item("Zoom Out", #selector(MainWindowController.zoomOut(_:)), key: "-"),
          .separator(),
          item(
            "Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), key: "f",
            modifiers: [.command, .control]),
        ]))

    main.addItem(
      submenu(
        "History",
        [
          item("Back", #selector(MainWindowController.goBackInHistory(_:)), key: "["),
          item("Forward", #selector(MainWindowController.goForwardInHistory(_:)), key: "]"),
          .separator(),
          item(
            "Home", #selector(MainWindowController.goHome(_:)), key: "h",
            modifiers: [.command, .shift]),
        ]))

    let window = submenu(
      "Window",
      [
        item("Minimize", #selector(NSWindow.performMiniaturize(_:)), key: "m"),
        item("Zoom", #selector(NSWindow.performZoom(_:)), key: ""),
        .separator(),
        item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:)), key: ""),
      ])
    main.addItem(window)
    NSApp.windowsMenu = window.submenu

    return main
  }

  private static func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
    let menu = NSMenu(title: title)
    for item in items { menu.addItem(item) }

    let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    holder.submenu = menu
    return holder
  }

  private static func item(
    _ title: String, _ action: Selector, key: String,
    modifiers: NSEvent.ModifierFlags = [.command]
  ) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
    item.keyEquivalentModifierMask = modifiers
    item.target = nil
    return item
  }

  /// A second shortcut for the item above it, kept out of sight.
  private static func hidden(_ item: NSMenuItem) -> NSMenuItem {
    item.isHidden = true
    item.allowsKeyEquivalentWhenHidden = true
    return item
  }
}
