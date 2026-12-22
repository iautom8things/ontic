# Back up and restore

Choose an empty location outside Ontic state. Protect the backup like a
private key. It contains config, peer keys, a database dump and executable
code. Back up external checkouts, their Git branches and provider settings
separately.

```sh
ontic stop
ontic backup create "$HOME/backup-1"
ontic backup verify "$HOME/backup-1"
```

Verification checks digests and reads the dump. Restore only a backup you
trust. Choose a new home directory that does not exist.

```sh
ontic backup restore "$HOME/backup-1" "$HOME/restored"
env -u XDG_CONFIG_HOME -u XDG_STATE_HOME -u XDG_DATA_HOME HOME="$HOME/restored" ontic start --foreground
```

Restore creates a managed cluster with fresh database passwords and checks
the instance identity. Keep the original stopped while the copy runs.
Sign in, open a project and check a saved decision before retiring the original.
