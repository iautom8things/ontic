# Install Ontic

Use a regular account with Python 3.12 or newer, Git, OpenSSL, curl and jq.
Ontic keeps its data in one SQLite file and needs no database server. Keep the
whole directory together. Run the first start in a terminal so you can see the setup code.

## Choose a download

There is no stable release yet. Every commit of main that passed its tests is
published as a build. To get the newest one, install the
[GitHub CLI](https://cli.github.com) and run

```sh
git clone https://github.com/iautom8things/ontic
build=$(ontic/bin/ontic-fetch --database sqlite) && "$build/bin/ontic" start
```

`ontic-fetch` checks GitHub's proof that the build came from this repository's
main branch, and refuses it otherwise. It needs no GitHub login. The build is
unpacked under `~/.local/lib/ontic/builds`. Keep that folder in place.

SQLite builds exist for macOS and x86_64 Linux. On arm64 Linux, use
`--database postgres` and have PostgreSQL 17 on your PATH.

### A stable release, once there is one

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

An install from before SQLite keeps its Postgres data until you
[move it](updates-rollback.md#move-from-postgres-to-sqlite).

## First five minutes

1. Open the printed loopback address with /setup on the same computer.
   If the code expired or locked, run `ontic setup-code` while Ontic is running.
   Enter the single-use code within ten minutes. Set your email and password.
   Pick Standard or Locked for how agents work. Settings, Safety changes it later.
2. In Projects, enter the full path of a local Git checkout. Choose Review repo,
   then Add repo and local board. Ontic can create a beadwork branch without
   switching branches. A checkout without a Git identity can use a private board.
3. Check a suggested decision against its file and line. Keep, edit or skip it.
   Find the saved decision under Truth and open Tickets to check the board.
4. Return to Home. Run `ontic status` to check the server. Follow
   [native CLI setup](native-harnesses.md) before starting a worker.
