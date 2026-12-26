# Previews

A preview is the app of a branch, running on the machine Ontic runs on. A thread or worker with its own
worktree shows **Open preview**. It opens a new tab, starts the app there if it is not running, and then
shows it. **Stop preview** is in the thread's More menu.

## Make a repository ready

Add one executable file, `bin/preview`. It starts the app on `127.0.0.1:$PORT` and stays in the
foreground:

```sh
#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
npm run migrate
exec npm run dev -- --port "$PORT"
```

Keep the data in the worktree, in a file or folder git ignores, so each branch has its own. A preview
cannot reach a database server.

## What a preview can reach

- **Files:** its own worktree, which it may write. The system's files, the language tools of mise, asdf,
  mix, bun and cargo, and the repository's git folder are there to read. The rest of the home folder and
  other checkouts are not.
- **Network:** none. It cannot reach the internet, a local database or Ontic. So its packages must be in
  the worktree already, as they are once an agent ran the tests there.
- **Logins:** none, and no `sudo`.

It still runs as the same user on the same machine, so this protects from mistakes, not from an attack on
the kernel.

## Limits

- Only on Linux with a systemd user session, version 254 or newer. Elsewhere there is no button.
- Preview N is at `http://preview-N.localhost:486N`, on loopback only. To see it from another computer,
  forward ports 4861 to 4866 over SSH, and open Ontic itself through a forwarded port as `localhost`.
- One worktree has at most one preview, and six run at a time. A seventh offers to stop the one idle longest and
  start in its place.
- A preview stops 3 hours after its last page closed, and after a day in any case.
- `systemctl --user list-units 'ontic-preview-*'` shows them. The app's log is `preview.log` in the
  worktree's git folder (`git rev-parse --git-dir`).
