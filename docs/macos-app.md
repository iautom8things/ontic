# Ontic.app, the desktop window

`Ontic.app` (`io.ontic.desktop`) opens Ontic in its own window with its own Dock
icon, Cmd+Tab entry and menu bar, instead of a browser tab. It is a thin
WKWebView client on `http://127.0.0.1:4848`. The server runs separately.
Quitting the desktop window leaves it running.

## Install

```sh
bin/ontic-app-install
```

This builds `~/Applications/Ontic.app` with the Command Line Tools
(`swiftc`, `codesign`, `iconutil`; no Xcode, no Homebrew), signs it ad hoc as
`io.ontic.desktop`, checks the signature with `codesign --verify --strict`, and
registers it with LaunchServices so Spotlight finds it.

The bundle keeps a hash of its sources in `Contents/Resources/source.sha256`,
inside the signature. Running the installer again with the same sources does
nothing, so the bundle, its executable and its CDHash stay the same and macOS
never asks for permissions again. Changed sources, or a bundle whose signature
no longer verifies, build a fresh bundle in a hidden `.ontic-app.*` directory
beside the destination and swap it in as one filesystem operation.

| Flag | Does |
| --- | --- |
| `--dest DIR` | Installs into `DIR` instead of `~/Applications` (also `ONTIC_APP_DIR`). |
| `--src DIR` | Builds from `DIR` instead of `macos/OnticApp`. |
| `--no-register` | Skips LaunchServices registration. Only `~/Applications` and `/Applications` register anyway. |
| `--relaunch` | Quits a running Ontic.app after the swap and opens the new build. |

Without `--relaunch`, a running app keeps the old build until you quit it with
Cmd+Q and open it again. The installer says so.

## Which server it opens

The first of these wins:

1. `--url <url>`: `open -n ~/Applications/Ontic.app --args --url http://127.0.0.1:4000` opens the dev server. An invalid `--url` exits 2 with a message instead of falling back to prod.
2. `ONTIC_URL` in the environment.
3. `defaults write io.ontic.desktop OnticURL <url>`.
4. `http://127.0.0.1:4848`.

The URL must be http or https with a host. Use `127.0.0.1`, not `localhost`:
the LiveView socket only accepts the origins `config/runtime.exs` lists.

`--ephemeral` keeps cookies, local storage, the window frame and the zoom out
of the saved profile. Smoke tests use it so they never touch the real sign-in.
`--help` prints the flags.

## What it does like a browser, and what it does not

- Sign-in, the theme cookie and unsent drafts persist in the app's own WebKit
  store (`~/Library/WebKit/io.ontic.desktop`, `~/Library/HTTPStorages/io.ontic.desktop`).
  The first launch asks you to sign in once.
- Links to Ontic's own pages, including a fact's source file, open in the app.
  Links to other sites and `mailto:` open in the default browser or mail app.
  Other schemes (`file:`, `javascript:`) do nothing.
- Attachments and files WebKit cannot show ask where to save them, starting in
  Downloads. A failed download says so.
- File pickers (thread images, transcript uploads) and the page's alerts and
  confirms (the leave-a-dirty-form question) show as native sheets.
- Alerts show as macOS notifications under Ontic's name. "Send a test alert"
  says whether macOS took it, only lists it in Notification Center or refuses
  it. A Focus such as Do Not Disturb keeps the banner away, and the app cannot
  see that. An app from before December 29, 2026 cannot say, so run the installer
  again.
- Annotate page takes its picture of the page as it stands, open sheets and
  widgets included, with no prompt. Any other browser sends a copy of the page
  as it stands, and the server draws it. What was typed inside a widget is
  only in the app's own picture.
- Closing the window (Cmd+W) hides it. The Dock icon, Spotlight or
  `open -a Ontic` bring it back with the page, scroll and drafts as they were.
  Cmd+Q quits.
- `open -a Ontic http://127.0.0.1:4848/tickets` opens that page in the window.

## Shortcuts

| Menu | Item | Keys |
| --- | --- | --- |
| Ontic | Hide, Hide Others, Quit | Cmd+H, Cmd+Opt+H, Cmd+Q |
| File | Copy Current URL | Cmd+Shift+C or Cmd+L |
| File | Close Window | Cmd+W |
| Edit | Undo, Redo, Cut, Copy, Paste, Paste and Match Style, Select All | the usual keys, Cmd+Opt+Shift+V for match style |
| View | Reload Page | Cmd+R |
| View | Annotate Page | Cmd+Shift+S, or the key picked in Settings, Keyboard shortcuts |
| View | Comment on a Part | |
| View | Actual Size, Zoom In, Zoom Out | Cmd+0, Cmd+= or Cmd++, Cmd+- |
| View | Enter Full Screen | Ctrl+Cmd+F |
| History | Back, Forward, Home | Cmd+[, Cmd+], Cmd+Shift+H |
| Window | Minimize, Zoom, Bring All to Front | Cmd+M |

Back and Forward do what the page buttons do, also while you type in a text field
or have a sheet or dialog open. They stay put in the screenshot drawer and while
you pick a part of the page. On pages without the
shortcut handler, WebKit handles history. Undo and Redo change strokes in
the screenshot drawer. Focus a text field to undo or redo typing instead.

The menu follows a changed key for Annotate Page. An app from before December 31, 2026
keeps showing Cmd+Shift+S there, though the page no longer lets that key act once it is
changed. Run the installer again and reopen the app to update the menu.

Cmd+K (the command palette) and Cmd+Left and Cmd+Right (cursor motion in the
composer) stay with the page; no menu item binds them. Zoom steps through 50%
to 300% and is remembered between launches. A two-finger swipe goes back and
forward.

## When the server is away

A page that is already open handles a restart itself: Ontic's reconnect banner
covers the few seconds of a ship and keeps drafts. A closed window connects
again too, so alerts go on after a restart.

When a page cannot load at all (the server is stopped, or a ship is
mid-restart), the window shows "Ontic is starting" with the address it waits
on. It checks again after 0.5, 0.5, 1, 1, 2, 2, 3 and then every 5 seconds, and
opens the page as soon as the server answers. Try now, or Cmd+R, checks at
once. A 403, 404 or 503 page from Ontic is a real answer and shows as is.

If the page's WebKit process crashes, the app reloads it. After three crashes
in 30 seconds it stops and shows a Reload page button instead.

## Troubleshooting

- **The window is blank or says Ontic is starting.** Check the server:
  `curl -sI http://127.0.0.1:4848/login`. The app recovers by itself once that
  answers.
- **It opens the wrong server.** Check `defaults read io.ontic.desktop OnticURL`
  and `ONTIC_URL`; `defaults delete io.ontic.desktop OnticURL` goes back to prod.
- **Spotlight cannot find it.** Run the installer without `--no-register`, or
  `mdimport ~/Applications/Ontic.app`.
- **Web Inspector.** Safari, Develop menu, Ontic. The app's page is
  inspectable.
- **Start over on sign-in and drafts.** Quit the app, then remove
  `~/Library/WebKit/io.ontic.desktop` and `~/Library/HTTPStorages/io.ontic.desktop`.

## Sources

`macos/OnticApp/` holds the app: `main.swift` (flags), `AppDelegate.swift`
(Dock, reopen, open URL), `MainWindowController.swift` (window, web view,
dialogs, downloads, recovery), `MenuBuilder.swift`, `Core.swift` (the rules,
Foundation only), `IconGenerator.swift` (draws the icon from
`ShellComponents.brand/1`) and `Info.plist`. `Tests/CoreTests.swift` checks
`Core.swift` without XCTest, which the Command Line Tools lack:

```sh
cd macos/OnticApp
swiftc -swift-version 6 -parse-as-library Core.swift Tests/CoreTests.swift -o /tmp/core-tests && /tmp/core-tests
```

In the full development checkout, `test/ontic/macos_app_test.exs` runs those checks, builds the app into a
scratch directory and checks the signature, the no-op second run, the rebuild
on a change, the repair of a tampered bundle and the invalid `--url` exit.
