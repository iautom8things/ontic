# Fetch a published build

Every push to main whose tests pass on both databases is published as a
prerelease. Its version is 0.2 and the number of commits on main. No one can
change it later. The newest 30 stay. There is a build for Apple silicon on
SQLite and one for Linux on ARM on Postgres.

```sh
bin/ontic-fetch --database postgres --installed "$running"
```

It finds the newest build for this machine, checks it, unpacks it below
`~/.local/lib/ontic/builds` and prints that folder. Point `--installed` at the
folder it printed last time, or at the commit of a build you made yourself. It
needs the GitHub CLI and no login, and it installs nothing. It refuses

* bytes that differ from the ones GitHub signed,
* a proof from another repository, workflow, branch or kind of runner,
* a build for another platform or database,
* a build that is not newer than the installed one.

When the files that build and check releases changed in between, it exits with 3
and names them. Read them, then run it again with `--approve` and the commit.
That approval also holds for later builds that leave those files as you read them.
Exit 4 means there is nothing newer. With `--min-age 60` it passes over builds that
are less than an hour old, so a bad build can still be taken back.

# Update offline

[Create and verify a backup](backup-restore.md). Leave space for a dump and
a second database. Confirm that share/update.pem beside bin matches the
release key you obtained independently. Never replace it from an update.

Extract the platform update tar into an empty directory. Keep update.json,
update.sig and release.tar.gz together.

For **Settings → Updates**, put those files under `local/update` in Ontic’s
state directory. The starter service checks the signed manifest there.
Choose **Check for updates**, then **Update now** or **Update when quiet**.
Leave the bundle in place until the service restarts. The service checks
for active work again before stopping the server and staging the clone.
During staging the browser disconnects. Ontic reconnects after startup.

For a manual update, run

```sh
ontic stop
ontic update "$HOME/ontic-update"
ontic start
ontic status
```

Ontic checks the signature, platform, archive digest and helper versions.
It migrates a database clone and probes both listeners before switching
the release and database together. If staging fails, check stage.log under
the local state directory. The prior database stays available.

## Roll back

Run `ontic stop`, `ontic rollback`, then `ontic start`. Rollback checks the
previous release against the current schema and keeps the active database.
If you need older data, restore a verified backup into a fresh home.

## Remove the service

Run `ontic uninstall` to remove the user service and keep your data. Remove
the software separately with its package manager. Only use
`ontic uninstall --erase-data` to delete local state, config and the managed
cluster or Compose volume. It leaves an external database and backups
outside the state directory intact.
