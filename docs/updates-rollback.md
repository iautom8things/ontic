# Fetch a published build

Every push to main whose tests pass on both databases is published as a
prerelease. Its version is 0.2 and the number of commits on main. No one can
change it later. The newest 30 stay. There is a build for Apple silicon and one
for Linux on Intel on SQLite, and one for Linux on ARM on Postgres. The build for
Intel Macs is on SQLite too. It takes longer, so it follows in a release of its
own, whose tag ends in `-darwin-x86_64`.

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

## Stable builds

Most people want a build that ran for a while and then gets only fixes. A branch
such as `stable/0.2` starts at a build of main that ran well. Each push to it
publishes a candidate for all four platforms on SQLite, once the tests passed. It
takes the files main already published for that commit as they are and builds
only the rest.

A candidate is the release `stable-0.2.60` with GitHub's pre-release label. Once
it ran for 7 days without a way back and without a severe bug, a maintainer takes
the label off. The files stay the same, since GitHub locks them.

```sh
gh release edit stable-0.2.60 --prerelease=false --latest --title 0.2.60
```

A fix goes to main first. Then `git cherry-pick -x` brings it to the stable branch,
and that push publishes the next candidate.

```sh
bin/ontic-fetch --database sqlite --channel stable
```

`--channel candidate` also takes a candidate. Without `--channel` it takes every
build of main. A stable build unpacks into a folder that ends in `-stable`, because
a fix can have the number of another commit on main.

# Update offline

[Create and verify a backup](backup-restore.md). Leave space for a
second copy of the database. Confirm that share/update.pem beside bin matches the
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
It migrates a copy of the database and probes both listeners before switching
the release and database together. If staging fails, check stage.log under
the local state directory. The prior database stays available.

## Roll back

Run `ontic stop`, `ontic rollback`, then `ontic start`. Rollback checks the
previous release against the current schema and keeps the active database.
If you need older data, restore a verified backup into a fresh home.

Ontic keeps only a hash of each sign-in since it lists your devices in
**Settings → Devices**. A release from before that cannot read the hashes, so after
a step back to one each browser asks for your password once.

## Move from Postgres to SQLite

New releases use SQLite. An older install keeps its Postgres database until it
takes one. The launcher that came with the Postgres release cannot make the
move, and refuses. So [install the new version](install.md) first and leave the old
one where it is, since going back needs it. Then use the new `ontic`:

```sh
ontic stop
ontic update
ontic start
```

Without a folder the update takes the release that came with this `ontic`, unless a
newer signed one waits in the state directory. Keep the folder of the new version
where it is, since Ontic runs from there.

The update copies every row into a new SQLite file, compares each one, counts
the rows of each table on both sides, migrates the file and probes it. Only then
does it switch. A failure leaves Postgres in place, and stage.log says why. Once
the new `ontic` has started the old install, **Settings → Updates** can make the
move too. It works for a managed, a Compose and an external database.

This works from Ontic 0.1.6 on. An older install must update to 0.1.6 first. The
update says so and changes nothing.

The old release and its Postgres data stay, stopped. `ontic rollback` goes back
to them, as they were at the move. What Ontic wrote since stays only in the SQLite
file, and the command names that file. It deletes neither. From there `ontic rollback`
returns to that same file, and `ontic update` copies Postgres into a new one.

If Homebrew already replaced the Postgres release, `ontic start` says so. Install
`postgresql@17`, put its bin folder on PATH and run the update. Rollback cannot
work then, since the old release is gone.

## Remove the service

Run `ontic uninstall` to remove the user service and keep your data. Remove
the software separately with its package manager. Only use
`ontic uninstall --erase-data` to delete local state, config, the SQLite files and
the managed cluster or Compose volume. It leaves an external database and backups
outside the state directory intact.
