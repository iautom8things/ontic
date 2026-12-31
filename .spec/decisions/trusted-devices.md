---
id: ontic.decision.trusted_devices
status: accepted
date: 2026-12-27
affects:
  - ontic.access
  - ontic.platform
  - ontic.web.shell
---

# Every browser, phone, app and linked machine is one kind of entry: a trusted device

Step 1 is built (`ontic.access.req.device_list`). The other steps are not. `ontic.access` describes what runs today, and each step changes that spec when it lands.

## Context

Signing in and linking take too many steps today. A new machine needs a setup code and its own password. Access over a tailnet needs a `tailnet_login` file. Linking two machines needs a form with eight fields, and the same shared key goes on both.

Before step 1 a browser got a session token of its own, but the token had no name, no list and no way to end one device from another. It was stored as it is, so whoever could read the database or a backup of it could sign in.

## Decision

A browser, a phone, Ontic.app and a linked machine are the same kind of entry: a name, a key of its own, when it was last seen, and Remove. There is one way to pair and one page that lists them all. In the end this replaces the password for each machine, the `tailnet_login` file and the link form.

The order of the work:

1. **Device list.** Names, last seen, Remove. The database holds only a hash of each token. A removal survives a restored backup.
2. **Phone pairing.** A signed-in device opens a window of five minutes and shows a QR code. The QR code carries a long secret that works once. Both screens show six characters for the owner to compare. The six characters never sign anyone in. The first device is confirmed on the machine itself.
3. **Ontic.app.** The app gets a token that works once, over a private socket that checks who is calling. It never comes over an open port or from a file. Touch ID confirms pairing a device and linking a machine.
4. **Linking over SSH.** One field for the host. Ontic shows the host's fingerprint and the exact line it will add on the other machine, and asks once. Each direction gets its own key.
5. **Help from Tailscale.** Ontic finds the tailnet, shows which account it belongs to and asks once. Who is calling decides who may ask to pair. It never signs anyone in.
6. **Passkeys.** An extra way to sign in, never the only one.

The password stays the way back in. A code printed in the machine's terminal works only while there is no owner.

## Limits to build around

- Agents run as the same system user as the owner. Whatever that user can read, an agent that runs free can read too. Signing in is a convenience and no wall against such an agent, and no local program is trusted because it is local.
- Passkeys do not work on `127.0.0.1`, or in the web view of an app without Apple's permission. `ts.net` is on the public suffix list, so one passkey can cover the machines of one tailnet.
- A machine can have more than one tailnet. A tagged machine has no user.
- A background service cannot answer a question SSH asks, and macOS has SSH access turned off until the owner turns it on.
- A phone that should reach other machines while one sleeps needs its own copy of the list and its own token for each machine. Machines that were offline when a device was removed have to refuse it too.

## Not chosen

- An embedded Tailscale node (tsnet). It would add a second program, in Go, to every release.
- Trusting every request that comes from this machine.

## Consequences

- Step 4 changes `ontic.decision.fleet_transport`, which says Ontic never writes `authorized_keys` or a key. The tunnel, its pinned port and the loopback listener stay.
- No step assumes how many machines there are, what kind they are or which one is on.
