import Foundation

/// The rules Ontic.app follows, kept free of AppKit and WebKit so
/// Tests/CoreTests.swift can check each one with plain swiftc.
enum Core {
  static let defaultURL = URL(string: "http://127.0.0.1:4848")!
  static let defaultsURLKey = "OnticURL"
  static let defaultsZoomKey = "OnticPageZoom"
  static let frameAutosaveName = "OnticMainWindow"
  static let recoveryHandlerName = "onticRecovery"

  static let usage = """
    Usage: Ontic [--url URL] [--ephemeral] [--help]

      --url URL     Open URL instead of http://127.0.0.1:4848. Must be http or https.
      --ephemeral   Keep cookies, window size and zoom out of the saved profile.
      --help        Print this help and exit.

    Without --url, Ontic reads ONTIC_URL, then the OnticURL default
    (defaults write io.ontic.desktop OnticURL <url>), then uses http://127.0.0.1:4848.
    """

  // MARK: Launch arguments and the base URL

  struct LaunchOptions: Equatable, Sendable {
    var url: URL?
    var ephemeral = false
    var help = false
  }

  enum ArgumentError: Error, Equatable, CustomStringConvertible {
    case invalidURL(String)
    case missingValue(String)

    var description: String {
      switch self {
      case .invalidURL(let value):
        return "Ontic: --url needs an http or https address with a host, got \"\(value)\"."
      case .missingValue(let flag):
        return "Ontic: \(flag) needs a value."
      }
    }
  }

  /// Reads Ontic's own flags. AppKit and LaunchServices add flags of their
  /// own (-psn_0_1234, -NSDocumentRevisionsDebugMode YES), so anything else
  /// passes through untouched.
  static func parseArguments(_ arguments: [String]) -> Result<LaunchOptions, ArgumentError> {
    var options = LaunchOptions()
    var index = 0

    while index < arguments.count {
      let argument = arguments[index]

      switch argument {
      case "--help", "-h":
        options.help = true
      case "--ephemeral":
        options.ephemeral = true
      case "--url":
        guard index + 1 < arguments.count else { return .failure(.missingValue("--url")) }
        index += 1
        guard let url = validURL(arguments[index]) else {
          return .failure(.invalidURL(arguments[index]))
        }
        options.url = url
      default:
        if argument.hasPrefix("--url=") {
          let value = String(argument.dropFirst("--url=".count))
          guard let url = validURL(value) else { return .failure(.invalidURL(value)) }
          options.url = url
        }
      }

      index += 1
    }

    return .success(options)
  }

  /// An http or https URL with a host, or nil.
  static func validURL(_ string: String?) -> URL? {
    guard let raw = string?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
      let components = URLComponents(string: raw),
      let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
      let host = components.host, !host.isEmpty,
      let url = components.url
    else { return nil }

    return url
  }

  /// --url, then ONTIC_URL, then the OnticURL default, then 127.0.0.1:4848.
  /// An invalid environment or defaults value falls through to the next one.
  static func resolveBaseURL(cli: URL?, environment: [String: String], defaultsValue: String?)
    -> URL
  {
    cli ?? validURL(environment["ONTIC_URL"]) ?? validURL(defaultsValue) ?? defaultURL
  }

  // MARK: The key of Annotate Page

  struct MenuKey: Equatable, Sendable {
    var key: String
    var shift = false
    var option = false
  }

  static let annotateKey = MenuKey(key: "s", shift: true)

  /// A key as the page writes it, "mod+shift+s", or nil when no menu item can hold it. A sign
  /// carries its Shift already, as Zoom In's + does.
  static func menuKey(_ text: String) -> MenuKey? {
    var parts = text.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
    guard parts.first == "mod", let last = parts.popLast() else { return nil }
    let held = parts.dropFirst()
    guard held.allSatisfy({ $0 == "alt" || $0 == "shift" }) else { return nil }

    let named = [
      "plus": "+", "arrowup": "\u{F700}", "arrowdown": "\u{F701}",
      "arrowleft": "\u{F702}", "arrowright": "\u{F703}",
    ]
    guard let key = named[last] ?? (last.count == 1 ? last : nil) else { return nil }
    return MenuKey(key: key, shift: held.contains("shift"), option: held.contains("alt"))
  }

  // MARK: Origins and navigation

  static func effectivePort(_ url: URL) -> Int? {
    if let port = url.port { return port }

    switch url.scheme?.lowercased() {
    case "http": return 80
    case "https": return 443
    default: return nil
    }
  }

  static func isSameOrigin(_ url: URL, _ base: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else {
      return false
    }

    return scheme == base.scheme?.lowercased() && host == base.host?.lowercased()
      && effectivePort(url) == effectivePort(base)
  }

  static let externalSchemes: Set<String> = ["http", "https", "mailto"]

  enum NavigationDecision: Equatable, Sendable {
    /// Load it in Ontic.app.
    case allow
    /// Hand it to the default browser or mail app.
    case openExternally
    /// Drop it.
    case cancel
  }

  /// Where a top-level navigation goes. Same-origin pages stay inside the
  /// app, because /files and every page need the session cookie.
  static func navigationDecision(for url: URL?, base: URL) -> NavigationDecision {
    guard let url else { return .cancel }
    if url.absoluteString == "about:blank" { return .allow }
    if isSameOrigin(url, base) { return .allow }
    if let scheme = url.scheme?.lowercased(), externalSchemes.contains(scheme) {
      return .openExternally
    }
    return .cancel
  }

  static func subframeAllowed(_ url: URL?, base: URL) -> Bool {
    guard let url else { return false }
    if url.scheme?.lowercased() == "about" { return true }
    return isSameOrigin(url, base) && url.path.wholeMatch(of: #/\/files\/widgets\/[A-Za-z0-9_-]{43}/#) != nil
  }

  // MARK: Annotate page

  /// How tall the view stands, in points, while a full page's picture is
  /// taken: the page's CSS height at this zoom, never under what shows and
  /// never over 4000 CSS pixels, as the server's own captures stop there.
  static func snapHeight(css: Double, zoom: Double, visible: Double) -> Double {
    guard css.isFinite else { return visible }
    return max(visible, min(css, 4000) * zoom)
  }

  // MARK: Alerts

  /// What macOS did with an alert, as the page's .Alerts hook reads it.
  enum AlertAnswer: Equatable, Sendable {
    /// macOS took it and banners are on for Ontic. A Focus can still keep the banner away, which
    /// no app can read.
    case taken
    /// In Notification Center only: banners are off for Ontic.
    case listed
    case refused
    case failed(String)

    var reply: [String: String] {
      switch self {
      case .taken: return ["result": "taken"]
      case .listed: return ["result": "listed"]
      case .refused: return ["result": "refused"]
      case .failed(let reason): return ["result": "failed", "reason": reason]
      }
    }
  }

  // MARK: Downloads

  static func isAttachment(_ contentDisposition: String?) -> Bool {
    guard let value = contentDisposition?.trimmingCharacters(in: .whitespaces) else {
      return false
    }

    return value.lowercased().hasPrefix("attachment")
  }

  /// A file name safe to put in a save panel: no path, no control
  /// characters, never empty.
  static func sanitizedFilename(_ suggested: String) -> String {
    let forbidden = CharacterSet(charactersIn: "/\\:").union(.controlCharacters)
    let cleaned =
      suggested
      .components(separatedBy: forbidden)
      .joined(separator: "-")
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: "."))

    return cleaned.isEmpty ? "download" : cleaned
  }

  // MARK: Load errors

  static let webKitErrorDomain = "WebKitErrorDomain"

  /// Cancelled loads (-999), interrupted frames (WebKit 102) and loads a
  /// plug-in took over (WebKit 204) are not outages.
  static func shouldIgnoreLoadError(domain: String, code: Int) -> Bool {
    switch (domain, code) {
    case (NSURLErrorDomain, NSURLErrorCancelled): return true
    case (webKitErrorDomain, 102), (webKitErrorDomain, 204): return true
    default: return false
    }
  }

  // MARK: Zoom

  static let zoomSteps: [Double] = [0.5, 0.75, 0.85, 0.9, 1.0, 1.1, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]

  enum ZoomDirection: Sendable { case zoomIn, zoomOut }

  /// The next step in the zoom table, clamped at both ends. A value
  /// between steps moves to the neighbouring step.
  static func zoom(from current: Double, _ direction: ZoomDirection) -> Double {
    let epsilon = 0.001

    switch direction {
    case .zoomIn:
      return zoomSteps.first { $0 > current + epsilon } ?? zoomSteps.last!
    case .zoomOut:
      return zoomSteps.last { $0 < current - epsilon } ?? zoomSteps.first!
    }
  }

  /// A saved zoom, or 1.0 when none is saved or it falls outside the table.
  static func restoredZoom(_ saved: Double?) -> Double {
    guard let saved, saved >= zoomSteps.first!, saved <= zoomSteps.last! else { return 1.0 }
    return saved
  }

  // MARK: Recovery

  static let retryBackoff: [Double] = [0.5, 0.5, 1.0, 1.0, 2.0, 2.0, 3.0, 5.0]
  static let probeTimeout: Double = 2.0

  /// Seconds to wait before probe number `attempt` (from 0). Holds at 5 s.
  static func retryDelay(attempt: Int) -> Double {
    retryBackoff[min(max(attempt, 0), retryBackoff.count - 1)]
  }

  /// Ontic answers HEAD on every page, so any status under 500 means the
  /// server is back.
  static func probeSucceeded(status: Int) -> Bool {
    status > 0 && status < 500
  }

  /// Counts WebContent crashes. Up to three reloads in 30 seconds happen
  /// by themselves; the next crash shows the recovery page instead.
  struct CrashGuard: Sendable {
    var limit = 3
    var window: TimeInterval = 30
    private(set) var reloads: [Date] = []

    init(limit: Int = 3, window: TimeInterval = 30) {
      self.limit = limit
      self.window = window
    }

    mutating func shouldReload(at now: Date) -> Bool {
      reloads.removeAll { now.timeIntervalSince($0) >= window }
      guard reloads.count < limit else { return false }
      reloads.append(now)
      return true
    }

    mutating func reset() { reloads.removeAll() }
  }

  enum RecoveryReason: Sendable {
    /// The server did not answer. The app probes and reloads by itself.
    case waiting
    /// The page crashed too often. It waits for a tap.
    case crashed
  }

  static func escapeHTML(_ text: String) -> String {
    var escaped = ""
    for character in text {
      switch character {
      case "&": escaped += "&amp;"
      case "<": escaped += "&lt;"
      case ">": escaped += "&gt;"
      case "\"": escaped += "&quot;"
      case "'": escaped += "&#39;"
      default: escaped.append(character)
      }
    }
    return escaped
  }

  /// host:port as the owner would type it, e.g. 127.0.0.1:4848.
  static func displayAddress(_ url: URL) -> String {
    let host = url.host ?? url.absoluteString
    guard let port = effectivePort(url) else { return host }
    return "\(host):\(port)"
  }

  /// The page Ontic.app shows while the server is away. Colors come from
  /// priv/look/tokens.json (canvas, ink, graphite, edge, line-strong,
  /// stuck-ink) and the mark from ShellComponents.brand/1. Waiting spins
  /// beside a quiet button because it retries by itself; crashed is broken,
  /// so it shows a stuck-ink icon and a primary button, the only way forward.
  static func recoveryHTML(target: URL, reason: RecoveryReason) -> String {
    let address = escapeHTML(displayAddress(target))
    let title: String
    let line: String
    let button: String
    let state: String
    let glyph: String

    switch reason {
    case .waiting:
      title = "Ontic is starting"
      line = "Waiting for Ontic at \(address). This page opens by itself once it answers."
      button = "Try now"
      state = "waiting"
      glyph = #"<span class="spinner" aria-hidden="true"></span>"#
    case .crashed:
      title = "This page keeps closing"
      line = "It closed 3 times in 30 seconds, so Ontic stopped reopening it."
      button = "Reload page"
      state = "crashed"
      glyph = """
        <svg class="failed" aria-hidden="true" viewBox="0 0 20 20" fill="currentColor"><path fill-rule="evenodd" \
        d="M18 10a8 8 0 1 1-16 0 8 8 0 0 1 16 0Zm-8-5a.75.75 0 0 1 .75.75v4.5a.75.75 0 0 1-1.5 0v-4.5A.75.75 0 0 1 10 5Zm0 10a1 1 0 1 0 0-2 1 1 0 0 0 0 2Z" \
        clip-rule="evenodd"/></svg>
        """
    }

    return """
      <!doctype html>
      <html lang="en">
      <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <meta name="color-scheme" content="light dark">
      <title>Ontic</title>
      <style>
      :root { --canvas: #FFFFFF; --ink: #141416; --graphite: #5C5C63; --edge: #84848A; --line-strong: #D2D2CD;
        --stuck-ink: #C21F2A; --tile: #141416; --on-tile: #FFFFFF; }
      @media (prefers-color-scheme: dark) {
        :root { --canvas: #1F1D1B; --ink: #F3EFEA; --graphite: #A8A29B; --edge: #827D77; --line-strong: #4C4742;
          --stuck-ink: #FF8F86; --tile: #F3EFEA; --on-tile: #1F1D1B; }
      }
      html, body { margin: 0; height: 100%; background: var(--canvas); color: var(--ink);
        font-family: system-ui, -apple-system, "SF Pro Text", "Helvetica Neue", sans-serif; }
      main { min-height: 100%; display: grid; place-items: center; padding: 24px; box-sizing: border-box; }
      .card { max-width: 420px; text-align: center; }
      .mark { width: 56px; height: 56px; border-radius: 12px; background: var(--tile); color: var(--on-tile);
        display: grid; place-items: center; margin: 0 auto 20px; }
      .mark svg { width: 28px; height: 28px; }
      h1 { font-size: 19px; font-weight: 600; margin: 0 0 8px; text-wrap: balance;
        display: flex; align-items: center; justify-content: center; gap: 8px; }
      [data-state="crashed"] h1 { color: var(--stuck-ink); }
      .failed { width: 20px; height: 20px; flex: none; }
      .spinner { width: 14px; height: 14px; flex: none; box-sizing: border-box; border-radius: 50%;
        border: 2px solid var(--line-strong); border-top-color: var(--ink); animation: spin 2400ms linear infinite; }
      @keyframes spin { to { transform: rotate(360deg); } }
      @media (prefers-reduced-motion: reduce) { .spinner { animation: none; } }
      p { font-size: 15px; line-height: 1.5; color: var(--graphite); margin: 0 0 20px; text-wrap: balance; }
      button { font: inherit; font-size: 15px; min-height: 44px; padding: 0 18px; border-radius: 8px;
        border: 1px solid var(--edge); background: var(--canvas); color: var(--ink); cursor: pointer; }
      [data-state="crashed"] button { border-color: var(--ink); background: var(--ink); color: var(--canvas); }
      button:focus-visible { outline: 2px solid var(--ink); outline-offset: 2px; }
      </style>
      </head>
      <body>
      <main>
        <div class="card" id="recovery" data-state="\(state)">
          <div class="mark" aria-hidden="true">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round">
              <circle cx="7" cy="7.5" r="3.2"/>
              <path d="M17 3.8l3.4 3.4-3.4 3.4-3.4-3.4z"/>
              <path d="M12 14.2l3.6 6.1H8.4z"/>
              <path d="M9.6 9.6l2 4M15.1 9.3l-2 4.2M10.2 7.4h3.4"/>
            </svg>
          </div>
          <h1 id="recovery-title">\(glyph)<span>\(title)</span></h1>
          <p id="recovery-line">\(line)</p>
          <button id="recovery-retry" type="button" onclick="window.webkit.messageHandlers.\(recoveryHandlerName).postMessage('retry')">\(button)</button>
        </div>
      </main>
      </body>
      </html>
      """
  }
}
