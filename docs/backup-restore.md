# Back up and restore

Choose an empty location outside Ontic state. Protect the backup like a
private key. It contains config, peer keys, a copy of the database and executable
code. Back up external checkouts, their Git branches and provider settings
separately.

```sh
ontic stop
ontic backup create "$HOME/backup-1"
ontic backup verify "$HOME/backup-1"
```

Verification checks digests and reads the database. Restore only a backup you
trust. Choose a new home directory that does not exist.

```sh
ontic backup restore "$HOME/backup-1" "$HOME/restored"
env -u XDG_CONFIG_HOME -u XDG_STATE_HOME -u XDG_DATA_HOME HOME="$HOME/restored" ontic start --foreground
```

Restore writes a new SQLite file, or on Postgres a managed cluster with fresh
database passwords. It checks the instance identity. Keep the original stopped while the copy runs.
Devices you removed after the backup was made are signed in again there, since the backup
does not know about them. Remove them again in **Settings → Devices**.
Sign in, open a project and check a saved decision before retiring the original.

## A SQLite build

A release built with `ONTIC_DB=sqlite` keeps its database in `ontic.db` in
Ontic's state directory. Never copy that file by hand while Ontic runs. Recent
writes sit in `ontic.db-wal` beside it. Leave these files out of file backup
tools too, and back up the snapshots. The commands below run in the release's
own folder.

Every night at 03:30 Ontic writes a checked snapshot to
`backups/nightly-DATE.db` in the state directory. It keeps the newest 7. The same job
keeps the newest 2 of the copies that updates leave as `pre-SHA.db`, and removes dumps
of an earlier Postgres build after 14 days. A file of any other name stays.
To take one by hand, whether Ontic runs or not:

```sh
bin/ontic eval 'Ontic.Release.snapshot("/absolute/path/ontic-copy.db")'
```

To restore one, stop Ontic first, then run

```sh
bin/ontic eval 'Ontic.Release.restore("/absolute/path/ontic-copy.db")'
bin/ontic eval 'Ontic.Release.migrate()'
```

Restore checks the snapshot before it changes anything, and refuses while Ontic
has the database open. The old database stays beside the new one as
`ontic.db.replaced-TIME`. In a starter install `ontic.db` is a link to a file in
`local`, and the old database stays beside that file. Delete it once you no longer need it. Migrate brings
an older snapshot up to the release you run. A device you removed in **Settings →
Devices** stays removed, because `removed-sign-ins.json` in the state directory names it.
Keep that file. A snapshot from before the device list still holds sign-ins that work
for up to 60 days, so protect it.

## Start quietly

`ONTIC_STAGE_MODE=quiet` starts a release only for signing in and reading, on
Postgres or SQLite. No job, agent, worker or poller runs, and Ontic calls no outside
service. It answers your other machines with 503, so messages for them stay queued.
It runs no git either, so a worktree's status and diff do not show. Jobs and queued
workers keep their place, and the next ordinary start runs them. Use it to look at
a restored database before you put it to work:

```sh
ONTIC_STAGE_MODE=quiet PHX_SERVER=true bin/ontic start
```

A session that was running when the copy was made still shows as running.
