import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  let baseURL: URL
  let ephemeral: Bool
  private var controller: MainWindowController?
  private var launchURL: URL?

  init(baseURL: URL, ephemeral: Bool) {
    self.baseURL = baseURL
    self.ephemeral = ephemeral
    super.init()
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    NSWindow.allowsAutomaticWindowTabbing = false
    NSApp.mainMenu = MenuBuilder.build()

    let controller = MainWindowController(baseURL: baseURL, ephemeral: ephemeral)
    self.controller = controller
    controller.start(at: launchURL ?? baseURL)
    controller.reveal()
  }

  /// Closing the window hides it, so the app stays in the Dock until Cmd+Q.
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    false
  }

  /// A Dock click, Spotlight or `open -a Ontic` brings the hidden window back
  /// with its page, scroll and drafts as they were.
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    controller?.reveal()
    return true
  }

  /// `open -a Ontic http://127.0.0.1:4848/tickets` opens that page here.
  /// Other origins are not Ontic's to open.
  func application(_ application: NSApplication, open urls: [URL]) {
    guard let url = urls.last(where: { Core.isSameOrigin($0, baseURL) }) else { return }

    if let controller {
      controller.open(url)
    } else {
      launchURL = url
    }
  }

  func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    true
  }
}
