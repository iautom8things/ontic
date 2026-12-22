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
