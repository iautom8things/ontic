import AppKit
import UserNotifications
import WebKit

/// The one window: a WKWebView on Ontic, with the native pieces a browser
/// tab would give it (dialogs, uploads, downloads) and a recovery page for
/// the seconds when the server is away.
@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation,
  WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, UNUserNotificationCenterDelegate
{
  /// The page's .Alerts hook posts here: WKWebView has no web Notification API.
  static let notifyHandlerName = "onticNotify"
  /// Annotate page asks here for the page's picture (assets/js/page_snap.js).
  static let snapHandlerName = "onticSnap"

  // WebKit retains its handlers for the lifetime of the web view.
  @MainActor
  private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler,
    WKScriptMessageHandlerWithReply
  {
    weak var owner: MainWindowController?

    init(_ owner: MainWindowController) {
      self.owner = owner
    }

    func userContentController(
      _ controller: WKUserContentController, didReceive message: WKScriptMessage
    ) {
      owner?.receive(message)
    }

    func userContentController(
      _ controller: WKUserContentController, didReceive message: WKScriptMessage
    ) async -> (Any?, String?) {
      guard let owner else { return (nil, "The window closed.") }
      if message.name == MainWindowController.notifyHandlerName { return await owner.notify(message) }
      return await owner.receiveSnapshot(message)
    }
  }

  private enum MenuCommand: String {
    case back, forward, undo, redo
  }

  private static let menuHandlerName = "onticMenu"
  // Its presence tells the page that the menu follows the key of Annotate page.
  private static let shortcutsHandlerName = "onticShortcuts"
  private var menuState: [String: Bool] = [:]

  let baseURL: URL
  let ephemeral: Bool
  let webView: WKWebView

  private var titleObservation: NSKeyValueObservation?
  private var lastRequestedURL: URL?
  private var recovery: (target: URL, reason: Core.RecoveryReason)?
  private var retryAttempt = 0
  private var probeTask: Task<Void, Never>?
  private var crashGuard = Core.CrashGuard()
  private var subtitleTask: Task<Void, Never>?
  private var downloadDestinations: [ObjectIdentifier: URL] = [:]
  private var hideAfterFullScreen = false

  private lazy var probeSession: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = Core.probeTimeout
    configuration.timeoutIntervalForResource = Core.probeTimeout
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    return URLSession(configuration: configuration)
  }()

  /// canvas in tokens.json: white by day, #1F1D1B at night, so a dark
  /// launch never flashes white before the first paint.
  private static let canvas = NSColor(name: "OnticCanvas") { appearance in
    appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
      ? NSColor(srgbRed: 0x1F / 255, green: 0x1D / 255, blue: 0x1B / 255, alpha: 1)
      : .white
  }

  init(baseURL: URL, ephemeral: Bool) {
    self.baseURL = baseURL
    self.ephemeral = ephemeral

    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = ephemeral ? .nonPersistent() : .default()
    configuration.preferences.isElementFullscreenEnabled = true
    webView = WKWebView(frame: .zero, configuration: configuration)

    let window = NSWindow(
      contentRect: Self.defaultFrame(),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false)
    window.title = "Ontic"
    window.minSize = NSSize(width: 640, height: 480)
    window.backgroundColor = Self.canvas
    window.isRestorable = false
    window.collectionBehavior.insert(.fullScreenPrimary)

    super.init(window: window)

    window.delegate = self
    window.contentView = webView
    let handler = WeakScriptMessageHandler(self)
    configuration.userContentController.add(handler, name: Core.recoveryHandlerName)
    configuration.userContentController.add(handler, name: Self.menuHandlerName)
    configuration.userContentController.add(handler, name: Self.shortcutsHandlerName)
    for name in [Self.snapHandlerName, Self.notifyHandlerName] {
      configuration.userContentController.addScriptMessageHandler(
        handler, contentWorld: .page, name: name)
    }
    UNUserNotificationCenter.current().delegate = self

    webView.navigationDelegate = self
    webView.uiDelegate = self
    webView.allowsBackForwardNavigationGestures = true
    webView.isInspectable = true
    webView.underPageBackgroundColor = Self.canvas
    webView.setValue(false, forKey: "drawsBackground")

    titleObservation = webView.observe(\.title, options: [.initial, .new]) { [weak self] view, _ in
      MainActor.assumeIsolated {
        let title = view.title ?? ""
        self?.window?.title = title.isEmpty ? "Ontic" : title
      }
    }

    if ephemeral {
      window.center()
    } else {
      if !window.setFrameUsingName(Core.frameAutosaveName) { window.center() }
      window.setFrameAutosaveName(Core.frameAutosaveName)
      webView.pageZoom = Core.restoredZoom(
        UserDefaults.standard.object(forKey: Core.defaultsZoomKey) as? Double)
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  private static func defaultFrame() -> NSRect {
    let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 920)
    let size = NSSize(width: min(1440, visible.width), height: min(920, visible.height))
    return NSRect(
      x: visible.midX - size.width / 2, y: visible.midY - size.height / 2,
      width: size.width, height: size.height)
  }

  // MARK: Showing and loading

  func start(at url: URL) {
    lastRequestedURL = url
    webView.load(URLRequest(url: url))
  }

  func reveal() {
    window?.makeKeyAndOrderFront(nil)
    NSApp.activate()
  }

  func open(_ url: URL) {
    if let recovery, recovery.reason == .waiting {
      self.recovery = (url, .waiting)
      probeNow()
    } else {
      start(at: url)
    }
    reveal()
  }

  // MARK: Window

  func windowDidBecomeKey(_ notification: Notification) {
    MenuBuilder.routeEditsToPage(true)
  }

  func windowDidResignKey(_ notification: Notification) {
    MenuBuilder.routeEditsToPage(false)
  }

  /// Closing hides the window and keeps the page alive behind it.
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if sender.styleMask.contains(.fullScreen) {
      hideAfterFullScreen = true
      sender.toggleFullScreen(nil)
    } else {
      sender.orderOut(nil)
    }
    return false
  }

  func windowDidExitFullScreen(_ notification: Notification) {
    guard hideAfterFullScreen else { return }
    hideAfterFullScreen = false
    window?.orderOut(nil)
  }

  // MARK: Menu actions

  @objc func copyPageURL(_ sender: Any?) {
    guard let url = recovery?.target ?? webView.url else { return }

    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(url.absoluteString, forType: .string)
    flashSubtitle("Copied URL")
  }

  @objc func reloadPage(_ sender: Any?) {
    if recovery != nil {
      retryFromRecovery()
    } else if webView.url == nil {
      start(at: lastRequestedURL ?? baseURL)
    } else {
      webView.reload()
    }
  }

  /// Annotate page and its picker, the same event every other way in sends.
  @objc func snapPage(_ sender: Any?) { dispatchSnap(part: false) }
  @objc func commentOnPart(_ sender: Any?) { dispatchSnap(part: true) }

  private func dispatchSnap(part: Bool) {
    reveal()
    webView.evaluateJavaScript(
      "window.dispatchEvent(new CustomEvent('ontic:snap', {detail: {part: \(part)}}))",
      completionHandler: nil)
  }

  @objc func actualSize(_ sender: Any?) { setZoom(1.0) }
  @objc func zoomIn(_ sender: Any?) { setZoom(Core.zoom(from: webView.pageZoom, .zoomIn)) }
  @objc func zoomOut(_ sender: Any?) { setZoom(Core.zoom(from: webView.pageZoom, .zoomOut)) }
  @objc func goBackInHistory(_ sender: Any?) {
    guard window?.isKeyWindow == true else { return }
    dispatchMenu(.back) { $0.goBack() }
  }

  @objc func goForwardInHistory(_ sender: Any?) {
    guard window?.isKeyWindow == true else { return }
    dispatchMenu(.forward) { $0.goForward() }
  }

  @objc func undoEdit(_ sender: Any?) { edit(.undo, sender) }
  @objc func redoEdit(_ sender: Any?) { edit(.redo, sender) }

  private var webViewHasFocus: Bool {
    window?.isKeyWindow == true && window?.firstResponder === webView
  }

  private func edit(_ command: MenuCommand, _ sender: Any?) {
    let action = NSSelectorFromString(command.rawValue + ":")
    guard webViewHasFocus else {
      NSApp.sendAction(action, to: nil, from: sender)
      return
    }
    dispatchMenu(command) { view in
      guard view.window?.isKeyWindow == true, view.window?.firstResponder === view else { return }
      NSApp.sendAction(action, to: nil, from: sender)
    }
  }

  // A mounted hook cancels the event even when a guard vetoes traversal.
  // Only an explicitly unclaimed command may fall back to AppKit.
  private func dispatchMenu(_ command: MenuCommand, fallback: @escaping (WKWebView) -> Void) {
    let event = NSApp.currentEvent
    let repeated = event?.type == .keyDown && event?.isARepeat == true
    webView.evaluateJavaScript("""
      (() => {
        let target = document.activeElement || document.body || document
        while (target.shadowRoot?.activeElement) target = target.shadowRoot.activeElement
        const command = new CustomEvent("ontic:menu", {
          detail: "\(command.rawValue)", bubbles: true, composed: true, cancelable: true
        })
        command.repeat = \(repeated)
        return target.dispatchEvent(command)
      })()
      """) { [weak webView] result, _ in
        if let webView, result as? Bool == true { fallback(webView) }
      }
  }

  @objc func goHome(_ sender: Any?) { open(baseURL) }

  private func validateEdit(_ command: MenuCommand) -> Bool {
    if webViewHasFocus && menuState["ownsEdit"] == true {
      return menuState[command == .undo ? "canUndo" : "canRedo"] == true
    }

    // AppKit validates the standard selector, not the controller's menu action.
    let action = NSSelectorFromString(command.rawValue + ":")
    guard let target = NSApp.target(forAction: action) else { return false }
    let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
    if let validator = target as? NSMenuItemValidation {
      return validator.validateMenuItem(item)
    }
    if let validator = target as? NSUserInterfaceValidations {
      return validator.validateUserInterfaceItem(item)
    }
    guard let manager = (target as? NSResponder)?.undoManager else { return false }
    return command == .undo ? manager.canUndo : manager.canRedo
  }

  func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    switch menuItem.action {
    case #selector(goBackInHistory(_:)), #selector(goForwardInHistory(_:)):
      guard window?.isKeyWindow == true else { return false }
      let back = menuItem.action == #selector(goBackInHistory(_:))
      if menuState["mounted"] == true {
        return menuState[back ? "canBack" : "canForward"] == true
      }
      return back ? webView.canGoBack : webView.canGoForward
    case #selector(undoEdit(_:)): return validateEdit(.undo)
    case #selector(redoEdit(_:)): return validateEdit(.redo)
    case #selector(snapPage(_:)), #selector(commentOnPart(_:)):
      return recovery == nil && webView.url != nil
    case #selector(actualSize(_:)): return webView.pageZoom != 1.0
    case #selector(zoomIn(_:)): return webView.pageZoom < Core.zoomSteps.last!
    case #selector(zoomOut(_:)): return webView.pageZoom > Core.zoomSteps.first!
    default: return true
    }
  }

  private func setZoom(_ zoom: Double) {
    webView.pageZoom = zoom
    if !ephemeral { UserDefaults.standard.set(zoom, forKey: Core.defaultsZoomKey) }
  }

  private func flashSubtitle(_ text: String) {
    subtitleTask?.cancel()
    window?.subtitle = text
    subtitleTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(1.5))
      guard !Task.isCancelled else { return }
      self?.window?.subtitle = ""
    }
  }

  // MARK: Navigation policy

  func webView(
    _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
  ) {
    if navigationAction.targetFrame?.isMainFrame == false {
      decisionHandler(Core.subframeAllowed(navigationAction.request.url, base: baseURL) ? .allow : .cancel)
      return
    }
    if navigationAction.shouldPerformDownload {
      decisionHandler(.download)
      return
    }

    let url = navigationAction.request.url

    switch Core.navigationDecision(for: url, base: baseURL) {
    case .allow:
      if let url, url.absoluteString != "about:blank" { lastRequestedURL = url }
      decisionHandler(.allow)
    case .openExternally:
      if let url { NSWorkspace.shared.open(url) }
      decisionHandler(.cancel)
    case .cancel:
      decisionHandler(.cancel)
    }
  }

  func webView(
    _ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
    decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
  ) {
    let disposition = (navigationResponse.response as? HTTPURLResponse)?
      .value(forHTTPHeaderField: "Content-Disposition")

    if !navigationResponse.canShowMIMEType || Core.isAttachment(disposition) {
      decisionHandler(.download)
    } else {
      decisionHandler(.allow)
    }
  }

  func webView(
    _ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload
  ) {
    download.delegate = self
  }

  func webView(
    _ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload
  ) {
    download.delegate = self
  }

  func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
    menuState = [:]
    // A page from before the setting says nothing, and its key is the first one.
    MenuBuilder.setAnnotateKey(Core.annotateKey)
    guard let url = webView.url, url.absoluteString != "about:blank" else { return }
    recovery = nil
    retryAttempt = 0
    probeTask?.cancel()
  }

  func webView(
    _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) {
    loadFailed(error)
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    loadFailed(error)
  }

  /// A live page that loses its socket is left alone: Ontic's own Reconnect
  /// hook handles that. Only a page that could not load at all lands here.
  private func loadFailed(_ error: Error) {
    let error = error as NSError
    guard !Core.shouldIgnoreLoadError(domain: error.domain, code: error.code) else { return }

    let failed = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL
    let target = recovery?.target ?? failed ?? lastRequestedURL ?? baseURL
    showRecovery(target, reason: .waiting)
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    menuState = [:]
    let target = recovery?.target ?? webView.url.flatMap { $0.absoluteString == "about:blank" ? nil : $0 }
      ?? lastRequestedURL ?? baseURL

    if crashGuard.shouldReload(at: Date()) {
      start(at: target)
    } else {
      showRecovery(target, reason: .crashed)
    }
  }

  // MARK: Recovery

  private func showRecovery(_ target: URL, reason: Core.RecoveryReason) {
    menuState = [:]
    let alreadyWaiting = recovery?.reason == .waiting && reason == .waiting
    recovery = (target, reason)
    webView.loadHTMLString(Core.recoveryHTML(target: target, reason: reason), baseURL: nil)

    switch reason {
    case .waiting:
      if alreadyWaiting { retryAttempt += 1 } else { retryAttempt = 0 }
      scheduleProbe(after: Core.retryDelay(attempt: retryAttempt))
    case .crashed:
      probeTask?.cancel()
    }
  }

  private func retryFromRecovery() {
    guard let recovery else { return }

    switch recovery.reason {
    case .waiting:
      probeNow()
    case .crashed:
      crashGuard.reset()
      self.recovery = nil
      start(at: recovery.target)
    }
  }

  private func probeNow() {
    retryAttempt = 0
    scheduleProbe(after: 0)
  }

  private func scheduleProbe(after delay: Double) {
    probeTask?.cancel()
    probeTask = Task { [weak self] in
      if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
      guard !Task.isCancelled else { return }
      await self?.probe()
    }
  }

  /// HEAD the page Ontic.app was opening. Any answer under 500 means the
  /// server is up, so the page loads again; otherwise wait the next step.
  private func probe() async {
    guard let recovery, recovery.reason == .waiting else { return }

    var request = URLRequest(url: recovery.target)
    request.httpMethod = "HEAD"
    request.timeoutInterval = Core.probeTimeout

    let status: Int
    do {
      let (_, response) = try await probeSession.data(for: request)
      status = (response as? HTTPURLResponse)?.statusCode ?? 0
    } catch {
      status = 0
    }

    guard !Task.isCancelled, let current = self.recovery, current.target == recovery.target,
      current.reason == .waiting
    else { return }

    if Core.probeSucceeded(status: status) {
      webView.load(URLRequest(url: current.target))
    } else {
      retryAttempt += 1
      scheduleProbe(after: Core.retryDelay(attempt: retryAttempt))
    }
  }

  private func receive(_ message: WKScriptMessage) {
    if message.name == Self.menuHandlerName {
      guard message.frameInfo.isMainFrame, recovery == nil,
        case .allow = Core.navigationDecision(for: webView.url, base: baseURL),
        let state = message.body as? [String: Bool]
      else { return }
      menuState = state
      return
    }

    if message.name == Self.shortcutsHandlerName {
      guard message.frameInfo.isMainFrame, recovery == nil,
        case .allow = Core.navigationDecision(for: webView.url, base: baseURL),
        let keys = message.body as? [String: String],
        let annotate = keys["annotate"].flatMap(Core.menuKey)
      else { return }
      MenuBuilder.setAnnotateKey(annotate)
      return
    }

    guard message.name == Core.recoveryHandlerName, recovery != nil,
      message.frameInfo.isMainFrame, webView.url?.absoluteString == "about:blank"
    else { return }

    retryFromRecovery()
  }

  // MARK: Annotate page

  /// The picture of Ontic's page as it stands, as base64 PNG: its scroll, its
  /// theme, its open sheets and its widgets, with no prompt. `height` is the
  /// page's height in CSS pixels; with `full` the view grows to it for the
  /// moment the picture takes, so what #main scrolls is drawn too.
  private func receiveSnapshot(_ message: WKScriptMessage) async -> (Any?, String?) {
    guard message.name == Self.snapHandlerName, message.frameInfo.isMainFrame,
      case .allow = Core.navigationDecision(for: webView.url, base: baseURL)
    else { return (nil, "Only Ontic's own page can be snapped.") }

    let body = message.body as? [String: Any]
    let full = body?["full"] as? Bool ?? false
    let height = (body?["height"] as? NSNumber)?.doubleValue ?? 0

    do {
      return (try await snapshot(full: full, cssHeight: height).base64EncodedString(), nil)
    } catch {
      return (nil, error.localizedDescription)
    }
  }

  func snapshot(full: Bool, cssHeight: Double) async throws -> Data {
    let size = webView.frame.size
    let tall = Core.snapHeight(css: cssHeight, zoom: webView.pageZoom, visible: size.height)

    if full, tall > size.height {
      webView.setFrameSize(NSSize(width: size.width, height: tall))
      // The page lays out at its new height over two frames; a window that
      // is covered draws none, so the wait ends by itself.
      _ = try? await webView.callAsyncJavaScript(
        "await new Promise(r => { setTimeout(r, 300); requestAnimationFrame(() => requestAnimationFrame(r)) })",
        contentWorld: .defaultClient)
    }
    defer { if webView.frame.size != size { webView.setFrameSize(size) } }

    let configuration = WKSnapshotConfiguration()
    configuration.afterScreenUpdates = true
    configuration.rect = webView.bounds
    let image = try await webView.takeSnapshot(configuration: configuration)

    guard let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
      let png = NSBitmapImageRep(cgImage: pixels).representation(using: .png, properties: [:])
    else { throw CocoaError(.fileWriteUnknown) }
    return png
  }

  // MARK: Alerts

  /// One alert from the .Alerts hook: `id` is the item's id, so a second
  /// alert for the same item replaces the first, and `path` is where a
  /// click lands. macOS asks for permission the first time. The page gets
  /// what macOS did with it.
  private func notify(_ message: WKScriptMessage) async -> (Any?, String?) {
    guard message.frameInfo.isMainFrame,
      let body = message.body as? [String: Any],
      let id = body["id"] as? String,
      let title = body["title"] as? String
    else { return (nil, "Only Ontic's own page can send an alert.") }

    let answer = await Self.show(
      id: id, title: title, text: body["body"] as? String ?? "",
      path: body["path"] as? String ?? "/")
    return (answer.reply, nil)
  }

  private nonisolated static func show(id: String, title: String, text: String, path: String)
    async -> Core.AlertAnswer
  {
    let center = UNUserNotificationCenter.current()
    do {
      guard try await center.requestAuthorization(options: [.alert, .sound]) else {
        return .refused
      }
      let content = UNMutableNotificationContent()
      content.title = title
      content.body = text
      content.userInfo = ["path": path]
      try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    } catch let error as UNError where error.code == .notificationsNotAllowed {
      return .refused
    } catch {
      return .failed(error.localizedDescription)
    }

    let settings = await center.notificationSettings()
    let banner = settings.alertSetting == .enabled && settings.alertStyle != .none
    return banner ? .taken : .listed
  }

  /// A click on an alert opens its path in the window, on Ontic's own host only.
  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let path = response.notification.request.content.userInfo["path"] as? String ?? "/"
    Task { @MainActor in
      if let url = URL(string: path, relativeTo: self.baseURL)?.absoluteURL,
        url.host == self.baseURL.host, url.port == self.baseURL.port
      {
        self.open(url)
      } else {
        self.reveal()
      }
    }
    completionHandler()
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    completionHandler([.banner, .list])
  }

  // MARK: New windows, uploads and dialogs

  /// target="_blank" and window.open: Ontic's own pages (a fact's source
  /// file) open here with the session cookie; other sites open in the
  /// default browser.
  func webView(
    _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
    for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
  ) -> WKWebView? {
    guard let url = navigationAction.request.url else { return nil }

    switch Core.navigationDecision(for: url, base: baseURL) {
    case .allow where url.absoluteString != "about:blank":
      webView.load(navigationAction.request)
    case .openExternally:
      NSWorkspace.shared.open(url)
    default:
      break
    }
    return nil
  }

  func webView(
    _ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
    initiatedByFrame frame: WKFrameInfo
  ) async -> [URL]? {
    guard let window = visibleWindow() else { return nil }

    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = parameters.allowsDirectories
    panel.allowsMultipleSelection = parameters.allowsMultipleSelection

    return await panel.beginSheetModal(for: window) == .OK ? panel.urls : nil
  }

  func webView(
    _ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
    initiatedByFrame frame: WKFrameInfo
  ) async {
    guard let window = visibleWindow() else { return }
    _ = await alert(message, buttons: ["OK"]).beginSheetModal(for: window)
  }

  /// LeaveGuard asks here before a dirty form is left behind.
  func webView(
    _ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
    initiatedByFrame frame: WKFrameInfo
  ) async -> Bool {
    guard let window = visibleWindow() else { return false }
    let response = await alert(message, buttons: ["OK", "Cancel"]).beginSheetModal(for: window)
    return response == .alertFirstButtonReturn
  }

  func webView(
    _ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
    defaultText: String?, initiatedByFrame frame: WKFrameInfo
  ) async -> String? {
    guard let window = visibleWindow() else { return nil }

    let field = NSTextField(string: defaultText ?? "")
    field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
    let panel = alert(prompt, buttons: ["OK", "Cancel"])
    panel.accessoryView = field
    panel.window.initialFirstResponder = field

    let response = await panel.beginSheetModal(for: window)
    return response == .alertFirstButtonReturn ? field.stringValue : nil
  }

  private func alert(_ message: String, buttons: [String]) -> NSAlert {
    let alert = NSAlert()
    alert.messageText = message
    for button in buttons { alert.addButton(withTitle: button) }
    return alert
  }

  /// A sheet needs a visible window, so a dialog from a hidden page shows it.
  private func visibleWindow() -> NSWindow? {
    if window?.isVisible == false { reveal() }
    return window
  }

  // MARK: Downloads

  func download(
    _ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String
  ) async -> URL? {
    guard let window = visibleWindow() else { return nil }

    let panel = NSSavePanel()
    panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)
      .first
    panel.nameFieldStringValue = Core.sanitizedFilename(suggestedFilename)
    panel.canCreateDirectories = true

    guard await panel.beginSheetModal(for: window) == .OK, let destination = panel.url else {
      return nil
    }

    // The save panel already asked before replacing a file, and WebKit
    // refuses a destination that exists.
    if FileManager.default.fileExists(atPath: destination.path) {
      try? FileManager.default.removeItem(at: destination)
    }
    downloadDestinations[ObjectIdentifier(download)] = destination
    return destination
  }

  func downloadDidFinish(_ download: WKDownload) {
    guard let destination = downloadDestinations.removeValue(forKey: ObjectIdentifier(download))
    else { return }
    flashSubtitle("Saved \(destination.lastPathComponent)")
  }

  func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
    downloadDestinations.removeValue(forKey: ObjectIdentifier(download))

    let error = error as NSError
    guard !(error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled),
      let window = visibleWindow()
    else { return }

    let alert = alert("The download did not finish", buttons: ["OK"])
    alert.informativeText = error.localizedDescription
    alert.beginSheetModal(for: window)
  }
}
