# Install Ontic

Use a regular account with Python 3.12 or newer, Git, OpenSSL, curl and jq.
Official starter bundles include PostgreSQL 17. Keep the whole directory
together. Run the first start in a terminal so you can see the setup code.

## Choose a download

On macOS, run `brew install iautom8things/tap/ontic` when the tap is available.

For the downloadable install.sh, first obtain the release public key and
verify the versioned script through an independent trusted channel. Do this
before downloading the archive. A key from the same unverified site cannot
establish trust. Never pipe a download into a shell.

For example, for version 0.1.0 run

```sh
sh install-0.1.0.sh 0.1.0 "$HOME/update.pem"
export PATH="$HOME/.local/lib/ontic-0.1.0/bin:$PATH"
```

The installer selects the platform and verifies the signature and digest.
For a manual glibc Linux install, download the archive, checksum list and
signature for linux-x86_64 or linux-arm64. Use the matching version and
target below. Stop on any error.

```sh
set -e
target=linux-x86_64
archive="ontic-0.1.0-$target.tar.gz"
openssl dgst -sha256 -verify "$HOME/update.pem" -signature "$target-SHA256SUMS.sig" "$target-SHA256SUMS"
grep -Fx "$(sha256sum "$archive")" "$target-SHA256SUMS"
mkdir "$HOME/ontic"
tar -xzf "$archive" -C "$HOME/ontic"
export PATH="$HOME/ontic/bin:$PATH"
```

## Choose PostgreSQL 17 once

- Run `ontic start` for a private cluster with a local socket.
- Run `ontic start --database compose` for a persistent Docker Compose volume.
  Only the database runs in Docker. The default address is 127.0.0.1:55432.
- For your own database, prepare ontic_local, pg_trgm, the restricted logins
  and password files in [database setup](local-install.md#select-the-database-on-first-start).
  Set ONTIC_DB_HOST and ONTIC_DB_PORT and run `ontic start --database external`.

## First five minutes

1. Open the printed loopback address with /setup on the same computer.
   If the code expired or locked, run `ontic setup-code` while Ontic is running.
   Enter the single-use code within ten minutes. Set your email and password.
2. In Projects, enter the full path of a local Git checkout. Choose Review repo,
   then Add repo and local board. Ontic can create a beadwork branch without
   switching branches. A checkout without a Git identity can use a private board.
3. Check a suggested decision against its file and line. Keep, edit or skip it.
   Find the saved decision under Truth and open Tickets to check the board.
4. Return to Home. Run `ontic status` to check the server. Follow
   [native CLI setup](native-harnesses.md) before starting a worker.
