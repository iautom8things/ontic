import Foundation

// A plain runner for Core.swift. CommandLineTools ships neither XCTest nor
// Testing, so this compiles beside Core.swift with
//   swiftc -swift-version 6 -parse-as-library Core.swift Tests/CoreTests.swift
// and exits 1 when any check fails.

nonisolated(unsafe) var failures: [String] = []
nonisolated(unsafe) var checks = 0

func check(_ condition: Bool, _ message: String, line: Int = #line) {
  checks += 1
  if !condition { failures.append("CoreTests.swift:\(line): \(message)") }
}

func checkEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String, line: Int = #line) {
  check(actual == expected, "\(message): expected \(expected), got \(actual)", line: line)
}

func url(_ string: String) -> URL { URL(string: string)! }

func parsed(_ arguments: [String]) -> Core.LaunchOptions? {
  if case .success(let options) = Core.parseArguments(arguments) { return options }
  return nil
}

func testArguments() {
  checkEqual(parsed([]), Core.LaunchOptions(), "no flags")
  checkEqual(
    parsed(["--url", "http://127.0.0.1:4000"])?.url, url("http://127.0.0.1:4000"), "--url value")
  checkEqual(
    parsed(["--url=https://ontic.example.ts.net"])?.url, url("https://ontic.example.ts.net"),
    "--url=value")
  checkEqual(parsed(["--ephemeral"])?.ephemeral, true, "--ephemeral")
  checkEqual(parsed(["--help"])?.help, true, "--help")
  checkEqual(
    parsed(["-psn_0_12345", "-NSDocumentRevisionsDebugMode", "YES"]), Core.LaunchOptions(),
    "AppKit flags pass through")

  for bad in ["not-a-url", "file:///etc/passwd", "javascript:alert(1)", "http://", "ftp://host"] {
    checkEqual(
      Core.parseArguments(["--url", bad]), .failure(.invalidURL(bad)), "--url \(bad) is refused")
  }

  checkEqual(Core.parseArguments(["--url"]), .failure(.missingValue("--url")), "--url alone")
}

func testURLPrecedence() {
  let cli = url("http://127.0.0.1:4000")
  let env = ["ONTIC_URL": "http://127.0.0.1:5000"]
  let saved = "http://127.0.0.1:6000"

  checkEqual(
    Core.resolveBaseURL(cli: cli, environment: env, defaultsValue: saved), cli, "--url wins")
  checkEqual(
    Core.resolveBaseURL(cli: nil, environment: env, defaultsValue: saved),
    url("http://127.0.0.1:5000"), "ONTIC_URL beats the default")
  checkEqual(
    Core.resolveBaseURL(cli: nil, environment: [:], defaultsValue: saved), url(saved),
    "the OnticURL default beats the built-in URL")
  checkEqual(
    Core.resolveBaseURL(cli: nil, environment: [:], defaultsValue: nil),
    url("http://127.0.0.1:4848"), "the built-in URL")
  checkEqual(
    Core.resolveBaseURL(
      cli: nil, environment: ["ONTIC_URL": "nonsense"], defaultsValue: "file:///tmp"),
    Core.defaultURL, "invalid env and defaults fall through")
}

func testOrigins() {
  let base = url("http://127.0.0.1:4848")

  check(Core.isSameOrigin(url("http://127.0.0.1:4848/files/abc#o-12"), base), "same origin path")
  check(Core.isSameOrigin(url("HTTP://127.0.0.1:4848/"), base), "scheme case")
  check(!Core.isSameOrigin(url("http://localhost:4848/"), base), "localhost is another origin")
  check(!Core.isSameOrigin(url("http://127.0.0.1:4849/"), base), "another port")
  check(!Core.isSameOrigin(url("https://127.0.0.1:4848/"), base), "another scheme")
  check(
    Core.isSameOrigin(url("https://Ontic.example.ts.net:443/x"), url("https://ontic.example.ts.net")),
    "default https port and host case")
  check(
    Core.isSameOrigin(url("http://example.com/"), url("http://example.com:80")),
    "default http port")
}

func testNavigation() {
  let base = url("http://127.0.0.1:4848")

  checkEqual(
    Core.navigationDecision(for: url("http://127.0.0.1:4848/threads/1"), base: base), .allow,
    "same origin")
  checkEqual(Core.navigationDecision(for: url("about:blank"), base: base), .allow, "about:blank")
  checkEqual(
    Core.navigationDecision(for: url("https://github.com/iautom8things/ontic"), base: base),
    .openExternally, "https elsewhere")
  checkEqual(
    Core.navigationDecision(for: url("http://localhost:4848/"), base: base), .openExternally,
    "http elsewhere")
  checkEqual(
    Core.navigationDecision(for: url("mailto:someone@example.com"), base: base), .openExternally,
    "mailto")
  checkEqual(
    Core.navigationDecision(for: url("file:///etc/passwd"), base: base), .cancel, "file")
  checkEqual(
    Core.navigationDecision(for: url("javascript:alert(1)"), base: base), .cancel, "javascript")
  checkEqual(Core.navigationDecision(for: url("slack://open"), base: base), .cancel, "custom")
  checkEqual(Core.navigationDecision(for: nil, base: base), .cancel, "no URL")
  let frame = "/files/widgets/" + String(repeating: "a", count: 43)
  check(Core.subframeAllowed(url("http://127.0.0.1:4848" + frame), base: base), "local widget")
  check(!Core.subframeAllowed(url("https://example.com" + frame), base: base), "foreign widget")
  check(Core.subframeAllowed(url("about:srcdoc"), base: base), "a widget's srcdoc frame")
  check(Core.subframeAllowed(url("about:blank"), base: base), "a blank frame")
  check(!Core.subframeAllowed(url("https://example.com/"), base: base), "a widget navigating out")
  check(!Core.subframeAllowed(url("http://127.0.0.1:4848/"), base: base), "a widget opening Ontic")
  check(!Core.subframeAllowed(nil, base: base), "a frame with no URL")
}

func testSnapHeight() {
  checkEqual(Core.snapHeight(css: 2400, zoom: 1, visible: 900), 2400, "a long page")
  checkEqual(Core.snapHeight(css: 2400, zoom: 1.25, visible: 900), 3000, "zoomed in")
  checkEqual(Core.snapHeight(css: 600, zoom: 1, visible: 900), 900, "a page that fits")
  checkEqual(Core.snapHeight(css: 90_000, zoom: 1, visible: 900), 4000, "a very long page")
  checkEqual(Core.snapHeight(css: .nan, zoom: 1, visible: 900), 900, "no height")
}

func testDownloads() {
  check(Core.isAttachment("attachment; filename=\"notes.pdf\""), "attachment")
  check(Core.isAttachment("  Attachment"), "attachment, any case")
  check(!Core.isAttachment("inline; filename=\"a.txt\""), "inline")
  check(!Core.isAttachment(nil), "no header")

  checkEqual(Core.sanitizedFilename("report.pdf"), "report.pdf", "plain name")
  checkEqual(Core.sanitizedFilename("../../etc/passwd"), "-..-etc-passwd", "path parts")
  checkEqual(Core.sanitizedFilename("a\u{0}b:c"), "a-b-c", "control and colon")
  checkEqual(Core.sanitizedFilename("  ..  "), "download", "empty after cleaning")
}

func testLoadErrors() {
  check(Core.shouldIgnoreLoadError(domain: NSURLErrorDomain, code: -999), "-999")
  check(Core.shouldIgnoreLoadError(domain: "WebKitErrorDomain", code: 102), "WebKit 102")
  check(Core.shouldIgnoreLoadError(domain: "WebKitErrorDomain", code: 204), "WebKit 204")
  check(
    !Core.shouldIgnoreLoadError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost),
    "cannot connect")
  check(
    !Core.shouldIgnoreLoadError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut), "timed out")
  check(
    !Core.shouldIgnoreLoadError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost),
    "connection lost")
  check(!Core.shouldIgnoreLoadError(domain: "WebKitErrorDomain", code: 999), "other WebKit")
}

func testZoom() {
  checkEqual(Core.zoom(from: 1.0, .zoomIn), 1.1, "in from 1")
  checkEqual(Core.zoom(from: 1.0, .zoomOut), 0.9, "out from 1")
  checkEqual(Core.zoom(from: 3.0, .zoomIn), 3.0, "clamped at the top")
  checkEqual(Core.zoom(from: 0.5, .zoomOut), 0.5, "clamped at the bottom")
  checkEqual(Core.zoom(from: 1.05, .zoomIn), 1.1, "between steps, in")
  checkEqual(Core.zoom(from: 1.05, .zoomOut), 1.0, "between steps, out")
  checkEqual(Core.restoredZoom(nil), 1.0, "nothing saved")
  checkEqual(Core.restoredZoom(1.25), 1.25, "saved step")
  checkEqual(Core.restoredZoom(9.0), 1.0, "out of range")
}

func testRecovery() {
  checkEqual(
    (0..<10).map(Core.retryDelay), [0.5, 0.5, 1.0, 1.0, 2.0, 2.0, 3.0, 5.0, 5.0, 5.0],
    "backoff holds at 5 s")
  check(Core.probeSucceeded(status: 200), "200")
  check(Core.probeSucceeded(status: 302), "302")
  check(Core.probeSucceeded(status: 404), "404")
  check(!Core.probeSucceeded(status: 503), "503")
  check(!Core.probeSucceeded(status: 0), "no response")

  var guardrail = Core.CrashGuard()
  let start = Date(timeIntervalSince1970: 1_000)
  check(guardrail.shouldReload(at: start), "first crash reloads")
  check(guardrail.shouldReload(at: start + 1), "second crash reloads")
  check(guardrail.shouldReload(at: start + 2), "third crash reloads")
  check(!guardrail.shouldReload(at: start + 3), "fourth crash in 30 s stops")
  check(guardrail.shouldReload(at: start + 31), "an old crash ages out")

  let html = Core.recoveryHTML(target: url("http://a&b.example:4848/"), reason: .waiting)
  check(html.contains("Ontic is starting"), "waiting title")
  check(html.contains("a&amp;b.example:4848"), "the address is escaped")
  check(html.contains("Try now"), "the retry button")
  check(html.contains("prefers-color-scheme: dark"), "dark colors")
  check(!html.contains("\u{2014}"), "no em dash")

  let local = Core.recoveryHTML(target: url("http://127.0.0.1:4848/threads"), reason: .waiting)
  check(local.contains("Waiting for Ontic at 127.0.0.1:4848."), "host and port")
  check(local.contains(#"data-state="waiting""#), "waiting state")
  check(local.contains(#"class="spinner""#), "waiting spins")
  check(local.contains("prefers-reduced-motion: reduce"), "the spinner stops under reduced motion")
  check(!local.contains(#"class="failed""#), "waiting is never red")

  let crashed = Core.recoveryHTML(target: Core.defaultURL, reason: .crashed)
  check(crashed.contains("Reload page"), "crashed")
  check(crashed.contains(#"data-state="crashed""#), "crashed state")
  check(crashed.contains(#"class="failed""#), "crashed shows the failure icon")
  check(!crashed.contains(#"class="spinner""#), "crashed does not spin")
  checkEqual(Core.escapeHTML("a&b<c>\"'"), "a&amp;b&lt;c&gt;&quot;&#39;", "escapeHTML")
  checkEqual(Core.displayAddress(url("https://ontic.example.ts.net")), "ontic.example.ts.net:443", "https port")
}

func testMenuKey() {
  checkEqual(Core.menuKey("mod+shift+s"), Core.annotateKey, "the first key")
  checkEqual(Core.menuKey("mod+j"), Core.MenuKey(key: "j"), "Cmd alone")
  checkEqual(Core.menuKey("mod+alt+shift+x"), Core.MenuKey(key: "x", shift: true, option: true), "all")
  checkEqual(Core.menuKey("mod+plus"), Core.MenuKey(key: "+"), "a plus")
  checkEqual(Core.menuKey("mod+?"), Core.MenuKey(key: "?"), "a sign holds its Shift")
  checkEqual(Core.menuKey("mod+alt+arrowup"), Core.MenuKey(key: "\u{F700}", option: true), "an arrow")
  for bad in ["", "s", "g h", "mod+", "mod+f5", "ctrl+s", "mod+hyper+s"] {
    checkEqual(Core.menuKey(bad), nil, "no menu key: \(bad)")
  }
}

func testAlertAnswers() {
  checkEqual(Core.AlertAnswer.taken.reply, ["result": "taken"], "taken")
  checkEqual(Core.AlertAnswer.listed.reply, ["result": "listed"], "listed")
  checkEqual(Core.AlertAnswer.refused.reply, ["result": "refused"], "refused")
  checkEqual(
    Core.AlertAnswer.failed("No room").reply, ["result": "failed", "reason": "No room"], "failed")
}

@main
struct CoreTests {
  static func main() {
    testArguments()
    testURLPrecedence()
    testOrigins()
    testNavigation()
    testSnapHeight()
    testAlertAnswers()
    testMenuKey()
    testDownloads()
    testLoadErrors()
    testZoom()
    testRecovery()

    if failures.isEmpty {
      print("CoreTests: \(checks) checks passed")
      exit(0)
    }

    for failure in failures { print(failure) }
    print("CoreTests: \(failures.count) of \(checks) checks failed")
    exit(1)
  }
}
