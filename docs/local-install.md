# Run a starter install

Use a fresh user account on macOS or Linux. The launcher needs Python 3.12+,
OpenSSL, Git, jq and curl. A release says in share/release.json which
database it was built for. Downloads use SQLite and need nothing more. A
Postgres release needs PostgreSQL 17 tools on PATH unless the distributor
included them in release/postgres. The launcher prefers the selected
release’s tools, then PATH. Backup verification and restore use the
launcher distribution before opening the backup.
Keep the launcher, its two Python modules and ontic-bootstrap in bin, with the assembled Mix release in release
and the Compose file at the package root. From a checkout after building
assets and a production release, package it, unpack the archive and run

```sh
bin/ontic start --foreground --browser-port 4848 --agent-port 4849
```

Keep the release directory in place. Use a terminal for the initial claim
code. Open the browser URL it prints. Both endpoints bind to loopback.
Omit --foreground to install io.ontic.server on macOS or ontic.service under
systemd --user. Without a user manager the launcher stays in the foreground.
Run ontic stop before changing ports. Start reuses the saved ports and mode.
Only ontic start writes the service file. An update keeps the one you have, so run
ontic stop and then ontic start once to get a newer one. On Linux one from before
KillMode=mixed stops the database together with Ontic, which then takes 30 seconds to end.
If a first migration fails, correct the release or database permissions and
run ontic start again. The launcher keeps the pending database and reuses
the bootstrap UUID. It records the installation after the migration and
permission checks pass.

Run ontic start --recover-config only to recover a missing instance from the
existing database identity. Restore a backup if the database itself is gone.

The launcher stores settings, release selections and the databases
under ~/.local/state/ontic/local by default. On SQLite each database is one
file there, and ontic.db in ~/.local/state/ontic is a link to the one in use.
Ontic, its nightly snapshot and bin/ontic eval always open ontic.db. On Linux it uses absolute
XDG_CONFIG_HOME, XDG_STATE_HOME and XDG_DATA_HOME values. The systemd unit
lives under the config root and updates under the data root. Relative values
fall back to the defaults under HOME. If HOME is not your login home, Ontic
refuses values that point into your login home, so that a second install never
works on the first one's database. Protect ~/.config/ontic and backups as
secrets. Run ontic status for liveness and ontic doctor inside a board for
provider, gate, scanner, board and database checks.

## Use personal profiles and boards

New installs enable Claude, Codex, Antigravity and Grok. Existing installs
keep their configured list. Starter installs use native accounts by default.
On a personal-only starter, sign in to Codex and wait for its Ask check to
pass. The first New thread, local or from a personal operator peer, creates
the starter agents in Ask. Ontic prefers a ready personal mapping, then a
ready profile named `default` or `personal` in enabled harness order.

To use a trusted profile manager, set absolute paths before running
`ontic start` in your shell.

```sh
export ONTIC_PROFILES_ROOT="$HOME/.config"
export ONTIC_SHIM_DIR="$HOME/.local/lib/agent-shims"
export ONTIC_BW_BOARDS="$HOME/src/one:$HOME/src/two"
ontic start
```

The registry root contains directories such as `codex-profiles` and
`claude-profiles`, each with a `config.json`. The shim directory supplies
`claude`, `codex` and `agy`. With only a shim directory, Ontic still checks
the native account. An explicit harness binary overrides its shim.
With a registry and neither override, Ontic searches the service path for
the executable and skips binaries inside Git checkouts.
Antigravity accepts `ONTIC_ANTIGRAVITY_BIN` or the shorter `ONTIC_AGY_BIN`.
The longer name wins when both are set. Empty values count as unset.
Health checks skip shims that a binary pin overrides.

Set `AGENTIC_PROFILELESS=1` as well on a machine with one login for each CLI
and no named profiles. Ontic then lists one profile, `default`, which is the
login in `~/.claude` and `~/.codex`. Choose whether it is personal or work in
Settings, Profiles and models. Agents and threads on a profile that the machine
does not have move to `default` when that keeps their domain.

Starter Codex sessions always use Ask and the workspace sandbox. Ontic
checks the account, hook and sandbox on start and resume, including when
you choose a named profile from the registry. New threads and threads
you switch to Codex save Ask without changing the agent. In the agent’s
own chat, choose Ask before switching to Codex. Ontic keeps your user
home in `HOME` and puts the profile directory in `CODEX_HOME`. Codex skips
automatic Exoterm mounts.

With a registry, `ontic doctor` checks for an executable and a profile that
Ontic can resolve for the same enabled harness. It checks configuration
without signing in to the provider or testing native sandbox support.
The optional colon-separated board paths belong to the personal domain.

The user service takes these values from the shell at start. Keep the exports
in your shell configuration for future starts. To remove them, stop Ontic,
unset the variables and start it again. Updates need no release file edits.

## Select a Postgres server on first start

This applies to a Postgres release only. A SQLite release takes no --database.

* **Managed** is the default. It creates a private PostgreSQL 17 cluster,
  reachable only through its user-owned socket directory.
* **Compose** needs Docker Compose. Run ontic start --database compose.
  Only Postgres runs in Docker. A per-install volume persists across restarts.
  Set ONTIC_DB_PORT to change the default 127.0.0.1 port 55432.
* **External** needs a dedicated PostgreSQL 17 database named ontic_local
  with pg_trgm installed. Set ONTIC_DB_HOST and ONTIC_DB_PORT, then run
  ontic start --database external. Use a trusted loopback tunnel or a Unix
  socket served by your own OS account. Place the files ontic_owner.password
  and ontic_app.password under
  ~/.config/ontic with mode 0600. The owner must own the database and tables,
  create objects in public and read all data for backup. Updates also need
  CREATEDB and access to the postgres maintenance database. The runtime login
  needs CONNECT, TEMPORARY and public USAGE, no memberships or elevated rights.
  As ontic_owner, set the defaults before the first migration.

```sql
ALTER DEFAULT PRIVILEGES IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO ontic_app;
ALTER DEFAULT PRIVILEGES IN SCHEMA public
  GRANT USAGE, SELECT, UPDATE ON SEQUENCES TO ontic_app;
```

## Tear down a temporary machine

On the machine you will delete, open Instances and turn on Temporary. On the one
that stays, open the link to it, choose Change this link and tick Keep copies.
Both are off until you do that, and neither needs a restart. Before you delete the temporary machine, open it under Instances and tap Prepare
for teardown. It then starts nothing new, and its page says what is still being
copied and what would be lost.

A script that deletes the machine can wait for the same answer:

```sh
ontic keep status --wait && your-teardown-command
```

It ends with 0 when the machine is safe to tear down, 2 when something would be
lost, and 1 otherwise. Files that Git ignores, such as `.env` files, are not looked at.

## Offline maintenance

Stop the server first. All maintenance runs on the host.

```sh
ontic stop
ontic backup create "$HOME/backup-1"
ontic backup verify "$HOME/backup-1"
ontic backup restore "$HOME/backup-1" "$HOME/restored"
env -u XDG_CONFIG_HOME -u XDG_STATE_HOME -u XDG_DATA_HOME HOME="$HOME/restored" ontic start --foreground
```

Use a new destination each time. Without a path the backup commands use
the local install's backup directory. Restore only trusted backups. Each
includes an executable release, nested config, peer keys, application state
and the database, as a checked SQLite snapshot or a custom-format dump.
Verification checks digests and reads the database. Restore writes a new
SQLite file, or a new managed cluster with fresh database passwords. It checks
the self UUID and leaves Ontic stopped.
Keep the original installation stopped while running the copy. External
checkouts, provider accounts and files outside Ontic need separate backups.

Run ontic update DIRECTORY with an offline bundle or place it under
~/.local/state/ontic/local/update. Without either, a newer launcher's ontic update
takes the release beside it. The distributor must supply a trusted
share/update.pem beside bin, independently of the bundle. The CLI verifies
update.sig over the exact bytes of update.json with OpenSSL dgst -sha256.
The manifest contains the lowercase SHA-256 of release.tar.gz in sha256,
platform (darwin-arm64, darwin-x86_64, linux-arm64 or linux-x86_64),
integer reader and min_reader, inclusive schema_min and schema_max migration
numbers, and a helpers object keyed by helper name including bw. Each value
contains version, a release-relative executable path in path and its lowercase
SHA-256 digest in sha256. The archive root contains bin/ontic and
share/helpers.json matching those pins. The
initial release can declare the same compatibility fields in share/reader.json.
A local build defaults to reader 1 and caps rollback at its installed schema.

Leave space for a copy of the database. The launcher migrates the clone,
checks the migrated schema against the signed range, boots it without session
recovery and checks both endpoints before changing the selected release
and database together. The prior database
remains available. Check the private stage.log in the local state directory
if the candidate fails. Run ontic rollback to select the previous compatible
release against the active database. After a move from Postgres to SQLite it
[goes back to the old database](updates-rollback.md#move-from-postgres-to-sqlite) instead. If Homebrew changed the previous release
in place, rollback checks the current reader against the saved minimum.
Staging uses a separate pair of temporary loopback ports so existing tabs
cannot reconnect. Run ontic start after maintenance.

Ontic uninstall removes the user service. Keep the distribution for reuse
or remove it with its package manager. Only uninstall --erase-data removes
local config, state, the SQLite files and the private cluster or Compose
volume. After a move to SQLite it leaves an old Compose volume. It never
drops an external database or deletes backups stored elsewhere. Erasure
checks the original config, state, data and service paths and the instance
UUID before stopping the service. If a path changed, restore the original
HOME and XDG values before retrying.

In the full development checkout, run `python3 -B test/host/local_install.py` after assembling the release to
rehearse the lifecycle of a Postgres build with disposable homes, a temporary signing key and
a private cluster. `test/host/sqlite_install.py` does it for SQLite. It installs the
last Postgres package, moves it to SQLite, goes back and moves again. Its first lines name
the two packages it needs.

## Install a signed download

This is for a stable release. There is none yet, so
[get the newest build](install.md#choose-a-download) instead.

Obtain the versioned installer and the release public key from a trusted
source before downloading the archives. Check their authenticity independently.
A key from the same unverified download cannot authenticate it. For example,
with version 0.1.0 and a trusted key in your home directory, run

```sh
sh install-0.1.0.sh 0.1.0 "$HOME/update.pem"
"$HOME/.local/lib/ontic-0.1.0/bin/ontic" start
```

The script verifies the platform checksum list with OpenSSL, checks the
exact archive name and digest, and unpacks under your account.

For offline updates, extract the matching platform-update.tar into a new
directory and pass that directory to `ontic update`. The launcher verifies
the inner archive and signed metadata against the installed key.

## Write the changelog

A build of main needs nothing. **Settings → Updates** reads its changes from GitHub, one line per merged
pull request. The type in the title decides the group: feat is New, fix and perf are Fixed.

A stable release has an entry in `priv/updates/CHANGELOG.md`, written for the people who use Ontic. Start
from the facts:

```sh
bin/ontic-changelog > facts.md
```

It lists every pull request since the last stable release with the part of its text that speaks to a user.
`--since` names another start. A maintainer lets a model write a first draft from that list, checks that
each item rests on a fact, and commits the entry before tagging the release.

## Build and verify starter downloads

Downloads use SQLite. Use a native macOS or glibc Linux host on arm64 or x86_64. Install the
versions in .tool-versions, Go 1.26.0, a C/C++ toolchain, Python 3.12+
and the prerequisites above. Fetch all dependencies for the notice inventory.
Run from the repository root with a fresh output directory.

```sh
# Use a clean build so native dependencies pick up these settings.
if [ "$(uname -s)-$(uname -m)" = Linux-x86_64 ]; then
  export MDEX_NATIVE_USE_LEGACY_ARTIFACTS=true
  export MARCH="-march=x86-64 -mtune=generic"
fi
export ONTIC_DB=sqlite
mix deps.get --check-locked
make scan-fixtures
MIX_ENV=prod mix compile --warnings-as-errors
MIX_ENV=prod mix assets.deploy
export SOURCE_DATE_EPOCH=$(git log -1 --format=%ct)
REQUIRE_BROWSER=1 python3 -Bu packaging/verify.py --out tmp/download
```

The verifier runs two fresh Mix release assemblies with the same compiled
inputs, toolchain, epoch and disposable RSA key. It compares the hashes of
both archive pairs. The release cookie is fixed because rel/env.sh.eex
disables Erlang distribution. Never enable distribution with this cookie.

The verifier boots with a fresh home and no Postgres tools on PATH. It tests a synthetic CLI and an absent CLI. REQUIRE_BROWSER=1 also
captures a PNG through Ontic.Parts.Snap, and a missing Chromium is fatal then. Each native runner must pass that.

To package once, run `MIX_ENV=prod mix release`, then
`bin/ontic-release --database sqlite --key PRIVATE.pem --release _build/sqlite/prod/rel/ontic --out DIR`.
Keep the signing key outside the release and output directory. Both commands include the full lock and license texts along with the
assembled Elixir, OTP and ERTS versions and bundled helper pins.
The dependency manifest records license_sha256 for every package notice.

The build of main for Postgres on Linux passes --postgres with a PostgreSQL 17
prefix. The packager then copies the Postgres programs, extension modules,
timezone data and shared libraries into the release, keeps the directory
suffixes Postgres needs, and rewrites library paths. Without --postgres a
Postgres package needs host PostgreSQL 17. The manifest lists each PostgreSQL
library under its owning package. The packager
reads Homebrew notices or Debian copyright files. For Homebrew libintl,
it includes the LGPL 2.1 text and the attribution from libintl.h.
Staging omits optional host dictionaries linked from outside the PostgreSQL
data tree. The package retains built-in dictionaries and timezone aliases.

Homebrew ships only a license index for LZ4. The packager checks that
the index declares BSD-2-Clause for lib/. For LZ4 1.x we pin the
BSD-2-Clause text from upstream lib/LICENSE in packaging/licenses/lz4-1.x.txt.
Versions 1.10.0 and 1.11.1 share that text. Review the license and digest
before accepting a new major version or a change to the notice.

Reader numbers follow major, minor and patch, then alpha.N, beta.N, rc.N
and stable in that order. Minor, patch and preview numbers must be below
1000. Use --reader to override this mapping for a custom release. Choose
a strictly increasing number. The default --min-reader is 1. The default
--schema-min is 0. The latest packaged migration sets the schema ceiling.

Dispatch Starter releases for a dry run. Before tagging, configure the
repository variable ONTIC_RELEASE_PUBLIC_KEY with the PEM public key.
Distribute it independently. Store the matching private PEM in the
ONTIC_RELEASE_KEY secret. Only the signing step on tag pushes receives it.
The build runners put the public key in the download and test with
disposable signatures. After all four pass, the separate publishing job
checks the tag against the workflow commit, signs the manifests and
checksums, removes the key, then verifies both signatures against the
embedded public keys. The tag must be v followed by the exact Mix version.

For the optional macOS desktop download set SIGN_IDENTITY and NOTARY_PROFILE
to the Developer ID and notarytool keychain profile. Run packaging/notarize.sh
to sign, notarize, staple and assess the app. The script writes the versioned
zip under tmp without installing or registering the app.
