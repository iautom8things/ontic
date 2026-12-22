import AppKit

let options: Core.LaunchOptions

switch Core.parseArguments(Array(CommandLine.arguments.dropFirst())) {
case .success(let parsed):
  options = parsed
case .failure(let error):
  FileHandle.standardError.write(Data("\(error)\n\n\(Core.usage)\n".utf8))
  exit(2)
}

if options.help {
  print(Core.usage)
  exit(0)
}

let defaultsValue = options.ephemeral ? nil : UserDefaults.standard.string(forKey: Core.defaultsURLKey)
let baseURL = Core.resolveBaseURL(
  cli: options.url, environment: ProcessInfo.processInfo.environment, defaultsValue: defaultsValue)

let app = NSApplication.shared
let delegate = AppDelegate(baseURL: baseURL, ephemeral: options.ephemeral)
app.delegate = delegate
app.setActivationPolicy(.regular)

// bin/ontic-app-install --relaunch sends SIGTERM. Quit the normal way so
// WebKit writes cookies and drafts before the process ends.
signal(SIGTERM, SIG_IGN)
let terminateSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
terminateSource.setEventHandler { MainActor.assumeIsolated { NSApp.terminate(nil) } }
terminateSource.resume()

app.run()
