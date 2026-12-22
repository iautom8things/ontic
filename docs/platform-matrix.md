# Ontic clients and hosts

Complete setup in a browser on the server at `http://127.0.0.1:4848/setup`.
The port can vary by instance. The browser and desktop window use the same
server and owner account. Each client keeps its own sign-in cookie.

| Client or feature | macOS host | Linux host |
| --- | --- | --- |
| Local browser, LiveView, Git and boards | Yes | Yes |
| [Swift Ontic.app](macos-app.md) | Optional WKWebView window, Dock and native menus | No native window |
| Mobile browser | Opted-in HTTPS ingress or existing Tailscale Serve | Opted-in HTTPS ingress |
| Archive | **immutable** with `UF_IMMUTABLE` | **tamper-evident** with SHA-256 |
| Detached process cleanup | Session tag and macOS orphan checks | Session tag, process tree and managed orphan checks in procfs |

Windows hosts, native mobile clients and direct LAN listeners are unsupported.
Quitting the Mac window leaves the server running. Archive import is optional.
macOS archive import and cleanup use `/usr/bin/python3` from the Command Line
Tools to call `fchflags` on a verified file descriptor. The helper preserves
other flags. An import with `require_immutable: true` fails on Linux before
copying anything.
A digest can reveal changes to a file while the database remains trustworthy.
It cannot prevent edits. Linux also verifies restored macOS transcripts.
Allow cache space for the files read together. Ontic unlinks each private
copy before writing any bytes and closes it after parsing.

An orphan sweep waits for the project’s import to commit or roll back.
After a crash, a sweep can remove a private staging directory once it is
five minutes old. If the contents do not match the recorded file identity,
Ontic keeps them for manual recovery.

## Linux services

Run the service as the user who owns its state. Ontic appends `ontic` to
each absolute XDG directory. Empty and relative settings use these defaults.

| Setting | Default root | Contents |
| --- | --- | --- |
| XDG_DATA_HOME | ~/.local/share | releases and current link |
| XDG_STATE_HOME | ~/.local/state | projects, uploads, archive, backups and logs |
| XDG_CONFIG_HOME | ~/.config | instance, identity and secrets |
| XDG_CACHE_HOME | ~/.cache | cache |

Set `ONTIC_LOG_FORMAT=journal` for stdout without ANSI or duplicate timestamps.
It takes precedence over file logging. Set `ONTIC_SERVICE_PATH` to colon-separated
absolute tool directories. Ontic searches those first, then the user's local bin,
inherited absolute PATH entries and standard system bins. No shell profile changes.
Native children and worktree commands inherit this search path.

Linux cleanup needs readable procfs
and Python 3.9 or newer at `/usr/bin/python3` with `os.pidfd_open` and
`signal.pidfd_send_signal`. The kernel and service policy must allow both calls.
If either call is unavailable or denied, Ontic logs a warning and leaves the
process alone. The chief directory is managed. A checkout outside managed
state never qualifies for cleanup by directory alone.

During rolling upgrades, the agent listener also accepts the legacy Fleet
Host `peer` over the local SSH tunnel. The connection must still come from
loopback, with no forwarding headers and no external Origin.

## Mobile browser

Leave `ONTIC_ACCESS_MODE` unset for direct loopback. Existing Tailscale Serve
hosts still require one exact configured login and owner authentication.

1. Configure an authenticated local reverse proxy with TLS on port 443.
   Forward HTTP and WebSocket traffic only to the browser listener on loopback.
   Exclude setup, capture tickets and the entire agent listener.
2. Give the proxy and Ontic the same random secret of at least 32 bytes.
   Store Ontic's copy in `proxy_token` in the config directory with mode 0600.
   Keep it out of request logs and client responses.
3. Strip client forwarding, Tailscale identity and proxy credential headers.
   Preserve the public Host and browser Origin. Set exactly one
   `X-Forwarded-Proto: https` and one `X-Ontic-Proxy-Token` with the secret.
   Disable automatic forwarding headers such as X-Forwarded-For.
4. Set `ONTIC_ACCESS_MODE=trusted_proxy` and
   `ONTIC_PROXY_ORIGINS=https://phone.example,https://tablet.example` on the
   service, substituting your exact lowercase origins. Restart and sign in.
   Each Origin must match the Host. Only GET and HEAD outside LiveView transport
   may omit Origin. Loopback names, including subdomains of
   `localhost`, wildcards, paths and custom ports are unsupported.

To disable this access, remove the proxy route and the two settings and restart.
