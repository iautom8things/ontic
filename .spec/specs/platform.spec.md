# Platform conventions and test isolation

The rules every Ontic stage builds on: where host files live, how tests stay
away from the owner's real home and live services, which test tier runs what, and
the database conventions that keep rollback safe and leave room for a second
instance. Stage A0 lays down Ontic.Paths, the test_helper tripwire, the
Makefile tiers and the migration lint. Stage B1 adds the instances row and
Ontic.Instances.

## Intent

An earlier project's tests wrote to ~/.brain and leaked a live token. On homebox a stray
test can reach live mcpd on 127.0.0.1:7425, where a card is a real Slack DM,
along with real bw boards, real profile homes and secret-scan's known-value
store. Ontic closes that by construction. Every root comes from config, test
runs put HOME and the XDG roots in tmp, and test_helper refuses to start when
anything still points at the real home or at mcpd. Each outside system sits
behind a behaviour so CI runs on fakes and homebox checks the real tool once.

CI has no harnesses, bw or mcpd, so the host and e2e tiers run on
homebox. A tier that ran zero tests proves nothing, so it fails. Each tier runs
once, where it can run, and reviewers cite that run.

The database conventions (UUIDv7 keys, ordering by time or seq, project_id on
project rows, additive migrations) keep a rollback from meeting a missing
column and make "everything about triage" a query by project when triage moves
to the work laptop.

Every File call in the VM waits its turn at one file server, so one read that
never returns stalls them all. On homebox macOS can hold a read that way: a
LaunchAgent reading a folder macOS guards (Documents, Downloads, iCloud Drive)
waits on a prompt nobody sees, and an iCloud file that is not downloaded waits
for the download. The vault sits in iCloud-synced Documents. So every read
that can reach those folders goes through Ontic.Ops.Disk, past the file
server and under a deadline, and Ontic.Ops.FileServerWatch says when the file
server itself is stuck and on what.

Modules: Ontic.Paths, Ontic.Instances, Ontic.Fleet.Store, Ontic.Fleet.Transport,
Ontic.Fleet.Transport.SshTunnel, Ontic.Fleet.Peer, Ontic.Fleet.Manager,
Mix.Tasks.Ontic.Lint.Migrations,
Ontic.Ops.Disk, Ontic.Ops.FileServerWatch, Ontic.Ops.HostLoad.

```yaml spec-meta
id: ontic.platform
kind: policy
status: draft
summary: >-
  Every host root comes from Ontic.Paths, and the test env puts all of them in
  a per-run tmp dir. test_helper refuses to run when a root sits under the real
  home or a URL points at 127.0.0.1:7425; every outside system (mcpd, bw,
  secret-scan, agent-usage, harness binaries, the archive freeze) sits behind
  a behaviour chosen by config, with a fake on PATH and a
  :host contract test. make gates-host and make e2e fail when zero tests ran.
  Keys are UUIDv7, lists order by inserted_at or a seq, every project-scoped
  row carries project_id, and Ontic.Instances answers "local" in week one.
  ontic.lint.migrations refuses drops, renames, type changes and NOT NULL
  without a default unless the migration carries @delayed_drop.
  Reads of paths macOS can hold go through Ontic.Ops.Disk, past the file
  server and under a deadline, and Ontic.Ops.FileServerWatch logs a stuck
  file server once and reports it on /healthz.
surface:
  - lib/ontic/compat/host_defaults.ex
  - lib/ontic/compat/host_file.ex
  - .github/workflows/ci.yml
  - bin/ontic
  - bin/ontic_db.py
  - bin/ontic_bundle.py
  - bin/ontic-bootstrap
  - test/host/sqlite_install.py
  - packaging/build_paths.py
  - packaging/cold_trial.py
  - packaging/verify.py
  - packaging/nightly.py
  - .github/workflows/nightly.yml
  - .github/workflows/stable.yml
  - bin/ontic-fetch
  - test/host/test_fetch.py
  - bin/ontic-changelog
  - test/host/test_changelog.py
  - test/host/test_packaging.py
  - config/config.exs
  - lib/ontic/paths.ex
  - lib/ontic/env.ex
  - lib/ontic/repo.ex
  - lib/ontic/repo/dialect.ex
  - lib/ontic/repo/import_postgres.ex
  - lib/ontic/repo/pool.ex
  - lib/ontic/repo/sqlite_json.ex
  - lib/ontic/repo/snapshot.ex
  - lib/ontic/repo/start_again.ex
  - lib/ontic/repo/watch.ex
  - lib/ontic/search/index.ex
  - lib/ontic/release.ex
  - lib/mix/tasks/ontic.sqlite.baseline.ex
  - priv/sqlite
  - lib/ontic/oban/lite_engine.ex
  - mix.exs
  - test/lint/postgres_sql.txt
  - lib/ontic/instances.ex
  - lib/ontic/fleet/store.ex
  - lib/ontic/fleet/copies.ex
  - lib/ontic/fleet/copies/kind.ex
  - lib/ontic/fleet/copies/receipts.ex
  - lib/ontic/fleet/copies/pull.ex
  - lib/ontic/fleet/copies/runner.ex
  - lib/ontic/fleet/copies/run.ex
  - lib/ontic/fleet/copies/room.ex
  - lib/ontic/fleet/copies/turn_use.ex
  - lib/ontic/fleet/copies/row.ex
  - lib/ontic/fleet/copies/thread_record.ex
  - lib/ontic/fleet/copies/session_record.ex
  - lib/ontic/fleet/copies/hold_record.ex
  - lib/ontic/fleet/copies/artifact_record.ex
  - lib/ontic/fleet/copies/own.ex
  - lib/ontic/fleet/copies/checkpoint_record.ex
  - lib/ontic/fleet/copies/worker_record.ex
  - lib/ontic/fleet/copies/swarm_record.ex
  - lib/ontic/fleet/copies/swarm_post_record.ex
  - lib/ontic/fleet/copies/pieces.ex
  - lib/ontic/fleet/copies/check.ex
  - lib/ontic/fleet/copies/inventory.ex
  - lib/ontic/fleet/copies/kept_check.ex
  - lib/ontic/fleet/copies/files.ex
  - lib/ontic/fleet/copies/conversations.ex
  - lib/ontic/fleet/copies/outside.ex
  - lib/ontic/fleet/copies/outside_domain.ex
  - lib/ontic/fleet/copies/transcripts.ex
  - lib/ontic/fleet/copies/session_files.ex
  - lib/ontic/fleet/copies/artifact_files.ex
  - lib/ontic/fleet/copies/attachment_files.ex
  - lib/ontic/fleet/copies/part_files.ex
  - lib/ontic/fleet/copies/kept_file.ex
  - lib/ontic/fleet/copies/file_pull.ex
  - lib/ontic/fleet/transport.ex
  - lib/ontic/fleet/reach.ex
  - lib/ontic/fleet/restarting.ex
  - lib/ontic/fleet/ssh_words.ex
  - lib/ontic/fleet/transport/ssh_tunnel.ex
  - lib/ontic/fleet/peer.ex
  - lib/ontic/fleet/manager.ex
  - lib/mix/tasks/ontic.lint.migrations.ex
  - lib/mix/tasks/ontic.lint.tests.ex
  - lib/ontic/ops/cmd.ex
  - lib/ontic/ops/no_requests.ex
  - lib/ontic/ops/disk.ex
  - lib/ontic/ops/disk_watch.ex
  - lib/ontic/ops/file_server_watch.ex
  - lib/ontic/ops/host_load.ex
  - lib/ontic/ops/capacity.ex
  - lib/ontic/ops/capacity/cpu_sup.ex
  - lib/ontic/ops/capacity/readings.ex
  - lib/ontic/ops/capacity/speed.ex
  - lib/ontic/ops/capacity/weight.ex
  - lib/ontic/ops/host_telemetry.ex
  - lib/ontic/ops/host_telemetry/history.ex
  - lib/ontic/ops/host_telemetry/readings.ex
  - lib/ontic/ops/host_telemetry/working.ex
  - lib/ontic/host_catalog.ex
  - lib/ontic/host_catalog/skills.ex
  - lib/ontic/host_catalog/mcp.ex
  - lib/ontic/logins.ex
  - bin/ontic-test-partitioned
  - test/test_helper.exs
  - Makefile
  - lib/mix/tasks/ontic.scan.fixtures.ex
  - config/test.exs
decisions:
  - ontic.decision.public_distribution
  - ontic.decision.starter_artifacts
  - ontic.decision.linux_platform
  - ontic.decision.postgres
  - ontic.decision.row_lock_order
  - ontic.decision.test_tiers
  - ontic.decision.fleet_transport
  - ontic.decision.where_work_starts
  - ontic.decision.spec_gate
  - ontic.decision.raw_transcripts
  - ontic.decision.host_config_read_only
  - ontic.decision.account_is_the_login
  - ontic.decision.terminals_need_no_setup
```

## Requirements

```yaml spec-requirements
- id: ontic.platform.public_distribution
  statement: >-
    The public repository shall hold the source, its public host defaults,
    tests and specs, and no operator files. CI runs the lints, the packaging
    tests and the full precommit suite in shards on every pull request and on
    main. A private copy of the repository runs CI only by hand. The release
    workflow builds the checkout it runs on.
    The source defaults to Starter, the built-in scanner and no hidden skills.
    Public mix setup builds pinned Beadwork, reconciles the instance before
    seeding and issues the first owner code. Verify setup on a fresh socket-only
    database. A contributor can claim ownership, sign in and create a local
    board without host tools. Release builds take SOURCE_DATE_EPOCH from the
    commit and omit build account paths from Linux runtime tools, libraries and
    generated modules. Release verification rejects account paths, builder
    names and private keys in both archives before signing.
    Cold trials shall verify the signed archive and use disposable homes,
    bundled PostgreSQL 17 and local repositories. Time unpack, healthy boot,
    owner claim through authenticated Home, board readability and a cited
    decision. Report nearest-rank p50, p90 and maximum. Any incomplete trial
    or install-to-Home p90 rounded to milliseconds of 180 seconds or more fails
    the batch. Stop the trial cluster before removing its data on any exit.
  priority: must
  stability: evolving
- id: ontic.platform.published_builds
  statement: >-
    A push to main shall publish one build per followed platform and database as
    an immutable prerelease, only after the tests passed on both databases. The
    job that runs project code holds no permission. The job that signs and
    publishes runs no project code. The version is the line and the number of
    commits on main. bin/ontic-fetch shall unpack a build only when its bytes
    match GitHub's proof, the proof names this repository, the publishing
    workflow called from CI on main and a GitHub-hosted runner, the platform and
    database fit, and the build is newer than the installed one. A change of the
    release files needs a person who approves what those files say now. A look
    that finds no newer nightly build shall ask GitHub's API nothing: the release
    feed on github.com names the builds, and the API answers when the feed does
    not. The release files of a commit are asked for once and kept beside the
    builds, and what cannot be read there is asked for again. A failed
    build or publish leaves the CI run green.
  priority: must
  stability: evolving
- id: ontic.platform.stable_builds
  statement: >-
    A push to stable/LINE shall publish one immutable candidate, stable-VERSION
    with GitHub's pre-release label, once the tests of its commit passed. It has a
    SQLite build for all four platforms or is not published: the files main
    published for that commit with their own proof, and new ones for the rest. A
    person makes it the stable release by taking the label off, which changes no
    file. bin/ontic-fetch takes a candidate only with --channel candidate and a
    stable release only with --channel stable or candidate, and accepts a proof
    from main or from the stable workflow on the branch of the same line.
  priority: must
  stability: evolving
- id: ontic.platform.watches_queue
  statement: >-
    Oban shall run a watches queue of 5 beside default and backfill, and the
    watches table, added by an additive migration with a UUIDv7 key, keeps
    every watch bound as a check constraint: kind, status, target type,
    backoff and end reason as listed text, max_runs 1 to 50, runs_count 0 to
    max_runs, an interval of 15 seconds or more on interval watches only,
    max_interval_seconds 15 to 3600 and consecutive_errors 0 to 3, with one
    active watch per target and dedupe key.
  priority: must
  stability: evolving
- id: ontic.platform.bounded_commands
  priority: must
  statement: "The command runners report a nonzero exit without crashing the caller. They stop a command on timeout or caller exit. The leaf runner also stops it at the output limit and leaves a completed process alone. A guarded command needs a start signal before execution. If process group setup fails with EPERM before the shell signals readiness, the guarded runner may retry once after cleanup within the same deadline. It never retries after sending the start signal, even if the command prints the same error. Its absolute deadline covers launch and execution, so resuming a stalled launcher after timeout cannot run the command. Before returning on leader exit or timeout, the guarded runner kills the process group and checks that it is gone. It reports an error if it cannot verify cleanup within the deadline. The group runner stops the entire process group and retries a SIGHUP only when the caller opts in."
- id: ontic.platform.stopped_commands_end
  statement: >-
    `Ontic.Ops.Cmd.stop/1` shall be the one way to stop a command that erlexec
    started, for a session's agent program, a worktree's setup, the checks of the
    agent programs, the house's own model calls and the tunnel to a linked
    machine. It returns at once. erlexec asks the command to end and kills it
    after its kill timeout. A process of its own asks again every second, at most
    30 times, until erlexec no longer lists the command, since erlexec can forget
    the kill. One that is still there after that gets a line in the log with its
    process id. The stop of Ontic itself goes through `Ontic.Ops.LastChildren`.
  priority: must
  stability: evolving
- id: ontic.platform.paths_single_source
  statement: >-
    The owner can override the downloads and vault roots with absolute paths in identity.json. Ontic.Paths applies these overrides when reading the configured roots.
    Ontic.Paths shall be the only source of host roots. Releases, the current
    release link, state, archive, uploads, project workdirs, backups, config
    and logs each come from the :ontic application config (the lib, state,
    config and logs keys under Ontic.Paths) through Ontic.Paths.roots/0 and
    its accessors releases_dir/0, current_link/0, state_dir/0, backups_dir/0,
    config_dir/0, logs_dir/0, archive_dir/1, uploads_dir/1, workdir/1 and
    helper_workdir/2, which names a helper session's own workdir
    helpers/<slug>--<session id> under the state root and raises
    ArgumentError unless the slug is one lowercase path segment (chief for
    the chief of staff) and the session id is a UUID, thread_workdir/2,
    which names a project thread's own workdir threads/<slug>--<thread id>
    under the state root and raises ArgumentError unless the slug is one
    lowercase path segment and the thread id is a UUID, and worker_brief/1,
    which names an ad-hoc worker's brief file workers/briefs/<ref>.md under
    the state root and raises ArgumentError unless the ref is one path
    segment of letters, digits, dots, underscores and dashes that starts
    with a letter or digit.
    Two read-only roots outside Ontic's own tree come the same way, from the
    downloads and vault keys through roots/1, downloads_dir/0 and vault_dir/0:
    Downloads, where an archive import reads, and the vault, which /files
    serves. A
    project root takes a slug that is one lowercase path segment and raises
    ArgumentError for anything else. Production code under lib/ outside
    lib/ontic/paths.ex contains no literal home path, no "~/" path expansion
    and no System.user_home call. The gate, which must read a leading tilde
    in an agent's command, does it through Ontic.Paths.expand_home/2 and
    Ontic.Paths.home/0.
  priority: must
  stability: evolving
- id: ontic.platform.linux_host
  priority: must
  stability: evolving
  statement: >-
    Both hosts support the browser. Only macOS supports the optional Swift
    Ontic.app WKWebView window. Windows hosts and native mobile apps are unsupported.
    Linux uses tamper-evident SHA-256 archive copies, refuses required immutability
    and verifies reads including cached pages. macOS sets and clears the
    user immutable flag through fchflags on a verified file descriptor.
    Linux procfs cleanup follows session tags and descendants across setsid,
    preserving unrelated terminals and unmanaged checkouts. Cleanup checks
    UID and start time even after reparenting. Verified reads include restored
    .jsonl files, reject symlink ancestry and parse an unlinked private copy.
    Linux cleanup requires PID descriptors and includes the managed chief
    directory. Native children and worktree commands search the service PATH
    first. Worktree commands append the harness tool directories and use
    that same PATH for executable lookup and launch unless explicitly overridden.
- id: ontic.platform.trusted_proxy
  priority: must
  stability: evolving
  statement: >-
    Direct loopback is the default. Explicit trusted_proxy ingress requires
    an authenticated loopback hop, exact HTTPS host and origin, stripped
    forwarding headers and normal owner sign-in. Refuse unexpected proxy
    headers with 403, including on the agent listener. Refused capture tickets
    return 404. Never proxy setup. Require a non-loopback proxy host on port
    443, exclude localhost subdomains and authenticate upgrades from proxy
    origins. Agent requests require a loopback peer and local Origin if present.
    Only the agent listener accepts the legacy Fleet Host peer alongside
    loopback names. Existing Tailscale Serve hosts retain exact login matching
    and missing-login diagnostics. Refusal pages can load the public stylesheet.
- id: ontic.platform.paths_prod_layout
  statement: >-
    Linux resolves releases, state, config and cache under ontic in their
    respective XDG homes with standard defaults and logs under state.
    A launcher whose HOME is not the login home refuses an XDG home inside
    the login home and names the variable to unset. Its settings open only
    the folders they were saved for, and stop leaves a managed cluster whose
    folder holds the settings of another installation.
    Journal mode writes plain stdout. Service PATH accepts absolute tool
    directories without touching dotfiles. On macOS, Ontic.Paths shall resolve releases and the
    current link under ~/.local/lib/ontic, the archive, uploads, project
    workdirs and backups under ~/.local/state/ontic, keys and passwords under
    ~/.config/ontic, and logs under ~/Library/Logs/ontic. Each root tied to a
    project (archive, uploads, workdir) includes the project's folder name as a path
    segment (its first slug, or a numbered one when that is taken), so two projects never share a directory.
  priority: must
  stability: evolving
- id: ontic.platform.test_roots_in_tmp
  statement: >-
    In the test env, every root Ontic.Paths returns shall sit inside one
    directory under System.tmp_dir!/0 whose name carries the OS pid of the
    test run, so two concurrent runs never share a root and no root sits under
    the real home. Keep this directory outside the protected Fleet socket prefix.
  priority: must
  stability: evolving
- id: ontic.platform.worktree_databases
  statement: >-
    In dev and test, a linked git worktree shall use its own databases and
    default ports, worked out in config/runtime.exs from the text of its .git
    file: ontic_dev_wt and ontic_test_wt with nine digits, and an even port from
    20000 with the agent endpoint on the next one. The main checkout, CI and a
    release keep ontic_dev, ontic_test, 4000 and 4001. ONTIC_LANE,
    ONTIC_DEV_DATABASE, PORT and AGENT_PORT still win, and MIX_TEST_PARTITION
    still goes on the end of the test database's name.
  priority: must
  stability: evolving
- id: ontic.platform.slow_transactions
  statement: >-
    Ontic.Repo shall log one info line for each outermost transaction whose
    function runs for 100 ms or more, whether it commits, rolls back or raises.
    The line holds the time, the function that opened the transaction, even
    when that was its last call or it went through Ontic.Ledger, and up to
    three Ontic callers. It holds no arguments and no data. A nested
    transaction logs nothing of its own, and an Ecto.Multi runs untimed.
    The slow_transaction_ms key under :ontic overrides the limit.
  priority: must
  stability: evolving
- id: ontic.platform.after_commit
  statement: >-
    Ontic.Repo.after_commit/1 shall run a function once the process's
    outermost transaction commits, in the order given, and at once when no
    transaction is open. A rollback or a raise drops it. A function that raises
    after the commit is logged and never changes the transaction's result.
  priority: must
  stability: evolving
- id: ontic.platform.portable_sql
  statement: >-
    Queries in lib shall use plain Ecto, or Ontic.Repo.Dialect where databases
    share no SQL, except for search, near matches, locks, the ledger's triggers
    and its change setting. Raw SQL that every database reads, such as a
    savepoint or the health check's probes, may stay. A query shall return
    true or false for a condition, text ids, lists and old values in their
    column's type, and match a fixed prefix by its letter case. It shall say
    where nulls sort when it orders by a column that can be null, and compare a
    JSON number or boolean as text only through the Dialect. A fact value
    shall read back with the type it was written with, so the text 123 never
    becomes a number, and a value stored by an earlier release reads the same.
    Each Ontic.Repo.Dialect form shall give the same value for the same input on
    Postgres and on SQLite, with these exceptions. SQLite folds letter case for
    ASCII only and adds fractions as floats. The text of a nested JSON value may
    differ in spacing, and the text of a very large or small number in notation.
    json_has gives the same value only for a part without nested values and
    without integers over 64 bits.
  priority: must
  stability: evolving
- id: ontic.platform.database_setting
  statement: >-
    ONTIC_DB shall pick the database a build is for: postgres, also when it is
    unset, or sqlite. Any other value stops Mix. A SQLite build has the build
    folder _build/sqlite and a Postgres build keeps _build, so the two share no
    compiled code. A Postgres build has the SQLite adapter in its tests only, so
    its release neither carries nor starts it. The adapter's native library is
    a download checked against the checksums in the locked package, or is built
    from that package's own source.
  priority: must
  stability: evolving
- id: ontic.platform.sqlite_write_gate
  statement: >-
    Ontic.Repo.Pool shall give a SQLite repo one connection that writes and
    several that only read. Each insert, update, delete and transaction shall
    wait its turn for the writer, outside SQLite, while reads go on. It may wait
    about a minute before it is refused, on top of its own timeout. SQL sent
    with Repo.query shall be refused when it writes without `write: true`, and a
    transaction with `write: false` shall use a reader. A release shall have four
    readers unless POOL_SIZE names another number. The writer shall cache 16 MB of
    the file and each reader 4 MB, since each connection keeps a cache of its own
    and 21 of them with 64 MB each held over a gigabyte. A read shall wait for a
    busy reader for as long as its own timeout, and the queue shall not refuse it
    before. Ecto's migrator shall work on this pool, except for schema changes
    outside a transaction.
  priority: must
  stability: evolving
- id: ontic.platform.sqlite_locks
  statement: >-
    On SQLite, a query's row lock shall be dropped before it is sent, and
    Ontic.Repo's transaction locks shall check that a transaction is open and
    raise when none is. The one writer already runs transactions one at a time.
  priority: must
  stability: evolving
- id: ontic.platform.vm_locks
  statement: >-
    Work too long for one transaction, which is copying archive files and a
    merge pass of a backfill run, shall hold a lock of this VM through
    Ontic.Repo.with_vm_lock/2 on both databases. It shall wait until the key is
    free, and a holder that dies shall let go. It shall raise inside a
    transaction, since its holder may be waiting for a write, and when its
    process already holds the key. Each async test has keys of its own. No
    database lock or transaction shall stay open during Git or file work. The
    lock says nothing to another OS process. The ship step waits for the old
    release to exit before it starts the new one, and a stage run has a database
    of its own, so no two releases do this work on one database.
  priority: must
  stability: evolving
- id: ontic.platform.sqlite_null_json
  statement: >-
    On SQLite, a nil map, list or embed shall be stored as NULL and never as the
    JSON text null, whether an insert, an update, an update_all or an insert_all
    writes it, so a null check, coalesce and a partial index see it.
  priority: must
  stability: evolving
- id: ontic.platform.sqlite_baseline
  statement: >-
    mix ontic.sqlite.baseline shall write priv/sqlite/baseline.sql, the tables,
    indexes and starting rows that the Postgres migrations make, from a scratch
    database it creates, migrates and drops. The same migrations shall give the
    same file on any server, whatever its collation. A column with a length limit
    keeps it as a check. The file holds no triggers, no search indexes and no Oban tables,
    and the task stops at an expression it has no SQLite form for. The first
    SQLite migration loads the file and carries the version of the newest
    Postgres migration in it. A Postgres test run fails when the file is stale.
    Once the file is marked frozen, the run fails instead when a later migration
    lacks a twin with its version in the other folder, or an older Postgres
    migration is not among those the file lists as covered, and the task writes
    nothing. A file brought up from the baseline shall have the tables, columns,
    keys, checks and indexes the Postgres migrations make now.
  priority: must
  stability: evolving
- id: ontic.platform.sqlite_upgrade
  statement: >-
    A SQLite build shall run priv/sqlite/migrations on one connection with
    foreign keys off, raise when a row then points at a missing one, and make
    the ledger's triggers again from the live tables, also when no migration was pending.
    So a new column shows in history, and a table built again to change a check
    keeps the rows that point at it. Ontic.Release.migrate/0, mix ecto.migrate
    and the test helper shall all go this way. Dropping the triggers with foreign
    keys on raises, and a SQLite dev server has no button that migrates.
  priority: must
  stability: evolving
- id: ontic.platform.sqlite_triggers
  statement: >-
    Ontic.Ledger.Triggers shall hold the audited tables with their key, project
    key, left out columns and refused updates, as the Postgres triggers have
    them. A test compares the two, and fails when Postgres gains a trigger
    function the SQLite triggers do not cover. Every connection that writes has
    recursive_triggers on, so a REPLACE is refused as the delete it is.
  priority: must
  stability: evolving
- id: ontic.platform.sqlite_search_tables
  statement: >-
    A SQLite build shall keep the full text tables Ontic.Search.Index lists, one
    of whole words and one of trigrams for each table under search, equal to
    their rows through triggers, also after a REPLACE, a cascade, a rollback, an
    undo and a VACUUM. The step that makes the triggers again after a migrate
    shall make and fill a search table only when its definition changed or one
    of its triggers is missing, and otherwise read the schema and write nothing.
    They hold only the index, never the text. SQLite shall split a text into the
    words Ontic.Search.Trigram splits it into, in time that grows with its length
    and not with its square.
  priority: must
  stability: evolving
- id: ontic.platform.sqlite_column_types
  statement: >-
    A SQLite column shall be declared BOOL when its audited Ecto field is a
    boolean, JSON_TEXT for a map or a list and JSON_TEXT_LIST for a list of maps,
    since the history triggers write a column's JSON by that type.
  priority: must
  stability: evolving
- id: ontic.platform.sqlite_test_files
  statement: >-
    On a SQLite build, each test shall use a database file of its own, copied from
    one that was migrated as a release is and then seeded, behind Ontic.Repo.Pool.
    A process with no test behind it is refused. Tests need no database server
    and keep their async setting.
  priority: must
  stability: evolving
- id: ontic.platform.sqlite_import
  statement: >-
    Ontic.Release.import_postgres/2 on a SQLite build shall copy a Postgres
    database into a new file, with Ontic stopped. The database must be at one of the
    build's SQLite migrations, or a little older as below. Behind the newest one,
    the migrate that follows makes the triggers.
    It reads one read-only snapshot, from a source named in full by its options,
    and never writes to it. A database from the schema of 0.1.6 up to the first SQLite
    one goes over too. The columns made in between get their defaults, and the
    owner's old tag is renamed after the comparison. It makes the tables, empties
    them, copies every row, makes the triggers, and then compares each row by a conversion the copy does
    not share. So no imported row leaves history and none is dropped. Each value
    shall be stored as the SQLite build itself stores it, also a time in
    change_rows.old, and a running job shall become available, one attempt lower.
    A table, column or type on one side only shall stop it by name. It shall name
    every row that breaks a check, a unique index or a foreign key and change
    none. The file gets its name when every check has passed, and a failure
    leaves none. It has mode 600 from the start. Each run writes a file of its
    own, and never replaces one that is at the target, also one that appears
    during the import. A JSON number shall keep every digit Postgres holds. With
    check: true it does all of this and keeps no file.
  priority: must
  stability: evolving
- id: ontic.platform.sqlite_unique_jobs
  statement: >-
    On SQLite, Oban shall insert each job through Ontic.Oban.LiteEngine in one
    write transaction, so that unique jobs asked for at once give one row. It
    shall cancel and delete jobs in one write transaction too, so that no queue
    claims a job between the read and the write.
  priority: must
  stability: evolving
- id: ontic.platform.sqlite_snapshot
  statement: >-
    Ontic.Repo.Snapshot.take/2 shall copy a SQLite database to one file with
    VACUUM INTO on a connection of its own that only reads, so the copy holds what
    is committed and no write waits for it. It checks the copy's integrity and
    foreign keys and that a migration has run on it, syncs it to disk, and only
    then renames it into place with mode 600. A failure leaves the file that was
    there and nothing partial. It refuses a path that is a database in use, the
    copied one included. Each copy writes a partial file of its own, so two at once
    do not touch each other's, and it deletes those that killed copies left in the
    folder over a day ago. On a SQLite build Ontic.Jobs.Backup shall save
    the running release's own database this way as nightly-<date>.db and keep the
    newest 7. Before that the job, and any migrate or import, renews the counts
    SQLite plans its queries by. Of the copies an update made, pre-<sha>.db and
    pre-<sha>-<id>.db, it keeps the newest 2 and all that are younger than an hour. The
    nightly-<date>.dump and pre-<sha>.dump files of an earlier Postgres build go after 14
    days. A Postgres build keeps the newest 2 pre-<sha>.dump files and all that are younger
    than 14 days. A failed copy deletes nothing, and no other file, link or folder is deleted. Ontic.Release.snapshot/1 writes one to a given path.
  priority: must
  stability: evolving
- id: ontic.platform.finished_rows
  statement: >-
    After a nightly backup that worked, Ontic.Retention.clean/1 shall delete a watch of a
    pull request that merged, closed or was stopped 60 days ago, a watch of a worker on a
    linked machine that waits for nothing for 30 days, a wake of Ontic's own for another
    machine that ended 30 days ago, a request of a linked machine after 7 days, and a
    refusal of a synced fact after a day. After 14 days it deletes the facts that a turn was
    given and did not cite, and the refs that tools handed out but for one of each fact
    that a session other than a background reader's got. 14 days after a backfill ended it
    shortens the list of each done archive chunk to its first item, which names its file. What
    is open, paused or refused stays, and so do an agent's messages, a swarm's messages, the
    inbox of a session and the last row that says on which machine a worker is, which a later
    start that never ran there does not replace. After a failed backup it deletes nothing.
  priority: must
  stability: evolving
- id: ontic.platform.sqlite_restore
  statement: >-
    Ontic.Release.restore/1 shall put a copy of a snapshot in place of a SQLite
    build's database. It refuses a snapshot that fails the checks of a new one, and
    a database another process has open, and then changes nothing. It folds the
    writes beside the old database into it, keeps it under a second name
    that ends in .replaced- and the time, and renames the copy over the first name.
    So a crash at any point leaves the old or the new database there, whole,
    and no file beside it that belongs to the other. An old database SQLite cannot
    read stays, with a message that says to move it away. Through a link it
    replaces the file the link names, and the link stays.
  priority: must
  stability: evolving
- id: ontic.platform.sqlite_shrink
  statement: >-
    Ontic.Repo.Shrink.run/2 shall make the database file of a SQLite build smaller with one
    VACUUM when at least a quarter of it is free, none ran in the last 7 days, no agent
    works, no update is under way, Ontic runs for an hour, and the disks of the file and of temporary files have
    twice its size free. Ontic.Jobs.DatabaseShrink asks at 05:15, 05:45, 06:15 and 06:45
    host local time, after the hour of the nightly backup. Reads go on meanwhile and writes
    wait, so it ends itself after 55 seconds, before a write is refused, and SQLite leaves
    the file as it was. The log then says how large the file is, and it asks again the next night. A Postgres build does nothing.
  priority: must
  stability: evolving
- id: ontic.platform.starter_sqlite
  statement: >-
    The starter launcher shall read from share/release.json which database a release
    is for. It shall start, update, roll back, back up and restore a SQLite release
    without any Postgres tool. An update works on a checked snapshot, and install.json
    selects the release and its database file in one rename. A Postgres install that
    takes a SQLite release shall be imported into a new file, with the rows of each
    table counted on both sides, and its release and cluster shall stay. An update
    with no folder named shall take the signed one in the state directory, or the
    release the launcher came with when that is newer. Rollback
    over that move selects both again and deletes neither. A failure shall leave the
    old release and database in place. A SQLite release shall refuse to start under a
    launcher that passes it a Postgres host.
  priority: must
  stability: evolving
- id: ontic.platform.sqlite_writer_health
  statement: >-
    On a SQLite build /healthz's database field shall fail once its check of the
    writer has waited a minute for a turn. The minute runs from the first report that
    found the writer busy, so only a report at least a minute after that one can
    fail, and Ontic.Repo.Pool can refuse writes before then. A write that holds the
    writer for less is no failure. One process at a time waits for a turn, over many
    reports if need be, and writes nothing when it gets one.
  priority: must
  stability: evolving
- id: ontic.platform.quiet_boot
  statement: >-
    ONTIC_STAGE_MODE=quiet shall boot a release for signing in and reading. It
    starts no Oban queue, plugin or cron entry, and its Oban peer never leads, so
    each job keeps its state and a later ordinary boot runs it once. It starts no
    child that needs background work: no session recovery, poller, watcher,
    fleet manager or worker supervisor. What a page could still start is refused:
    an agent session, a model run, a tunnel to a peer, the delivery of a draft,
    before its claim, a worker start, before its row changes, any HTTP request, and
    any outside command but sqlite3, secret-scan and the browser that takes a picture
    of one of Ontic's own pages. That includes every git command, so a worktree's
    status and diff do not show. Every /peer/v1 route answers 503, so a message
    waiting for another machine stays queued. ONTIC_STAGE_MODE=1 keeps its session recovery, and any
    other value stops the boot.
  priority: must
  stability: evolving
- id: ontic.platform.reference_checks
  statement: >-
    A thread group member and a project whose group, agent, thread, repo node
    or space does not exist shall be refused before the write, with the
    changeset error the foreign key gives. A rescue that falls back on a failed
    query, or tells one failure from another, shall name it through
    Ontic.Repo.Dialect.
  priority: must
  stability: evolving
- id: ontic.platform.postgres_sql_counts
  statement: >-
    mix ontic.lint.literals shall count each lib file's Postgres-only SQL
    sites outside Ontic.Repo.Dialect and refuse a file whose count differs from
    test/lint/postgres_sql.txt. The sites include Ecto.UUID dumps and loads that
    reach a query and a distinct that names fields. A lower count passes once its
    line is lowered, so the counts only fall.
  priority: must
  stability: evolving
- id: ontic.platform.test_helper_tripwire
  statement: >-
    test/test_helper.exs shall refuse to start ExUnit, exiting non-zero before
    any test runs with a message naming the offending root or URL, when any
    Ontic.Paths root resolves under the OS user's real home directory (even
    when HOME has been redirected to tmp) or when any URL in the application
    config points at port 7425 on 127.0.0.1 or localhost.
  priority: must
  stability: evolving
- id: ontic.platform.make_redirects_home
  statement: >-
    Every Makefile target that runs tests (gates, gates-host, e2e and e2e-agy)
    shall export HOME, XDG_STATE_HOME, XDG_DATA_HOME, XDG_CONFIG_HOME and
    XDG_CACHE_HOME pointing inside a fresh tmp directory before mix starts, so
    a path built from the environment lands in tmp rather than in the owner's
    home. Only ASDF_DATA_DIR and MIX_HOME keep their real values, and the tmp
    HOME gets a copy of the real ~/.tool-versions, so the toolchain still
    loads in a directory that pins no version of its own.
  priority: must
  stability: evolving
- id: ontic.platform.readable_certificates
  statement: >-
    At boot Ontic.Certificates shall leave each system certificate that the HTTP
    client cannot read out of OTP's store, before anything makes a request, so
    one such certificate breaks no HTTPS request of this VM and no request needs
    options of its own for it. The other certificates still verify each server.
    A slow keychain holds the boot for at most 5 seconds. A request to GitHub,
    Linear or Exoterm that gets no answer leaves the reason in the log.
  priority: must
  stability: evolving
- id: ontic.platform.no_real_sockets
  statement: >-
    In the CI tier, an HTTP request made through Req that no Req.Test stub
    answers shall raise instead of opening a network socket.
  priority: must
  stability: evolving
- id: ontic.platform.test_children_off
  statement: >-
    In the test env the application shall start without the profiles watcher,
    the mcpd poller, the Recovery task and Oban's cron plugin, and Oban runs
    with testing set to :manual.
  priority: must
  stability: evolving
- id: ontic.platform.boundaries_behind_behaviours
  statement: >-
    Each outside system (mcpd, bw, secret-scan, agent-usage, the harness
    binaries and the archive freeze) shall be reached only through
    a behaviour whose implementation module is read from application config.
    No production module other than that implementation shells out to the
    tool or opens a connection to it.
  priority: must
  stability: evolving
- id: ontic.platform.boundary_fakes_and_host_contracts
  statement: >-
    Each boundary behaviour shall have a fake that the test env selects (an
    executable under test/support/bin, first on PATH, for a CLI; a Req.Test
    stub for an HTTP service) and at least one test tagged :host that runs the
    real tool with HOME and the XDG roots in tmp and checks the output shape
    and exit codes the implementation relies on.
  priority: must
  stability: evolving
- id: ontic.platform.tier_tags
  statement: >-
    The mix test run inside mix precommit shall exclude tests tagged :host,
    :concurrency and :e2e. make gates-host runs only the :host and
    :concurrency tests. make e2e runs only the tests tagged e2e: true and
    never the Antigravity e2e tests, which carry e2e: :agy and which only
    make e2e-agy runs.
  priority: must
  stability: evolving
- id: ontic.platform.zero_tests_fail
  statement: >-
    make gates-host, make e2e and make e2e-agy shall exit non-zero when mix
    test reports 0 tests, even when mix test itself exits 0. They also exit
    non-zero whenever mix test does. Doctests count as tests, so a run of
    doctests alone passes.
  priority: must
  stability: evolving
- id: ontic.platform.gates_host_secret_scan
  statement: >-
    make gates-host shall screen test/fixtures with Ontic.Secrets.Builtin and fail
    on any finding except exact protocol placeholders. Match the ONTIC_MCP_TOKEN
    field exactly, scan in sorted order and refuse a symlink root. Report only file, line and rule.
  priority: must
  stability: evolving
- id: ontic.platform.schema_conventions
  statement: >-
    Every table Ontic defines (Oban's and Ecto's own tables excepted) shall
    have a UUIDv7 primary key generated in Elixir and utc_datetime_usec
    timestamps, and no such table has an integer or serial key. Enum-valued
    columns are text with a check constraint listing the allowed values.
  priority: must
  stability: evolving
- id: ontic.platform.list_ordering
  statement: >-
    Display lists shall order by inserted_at or a seq column, never by id.
    A query may order by id only to acquire row locks in a consistent order
    with an explicit FOR UPDATE or FOR SHARE clause.
  priority: must
  stability: evolving
- id: ontic.platform.project_id_on_rows
  statement: >-
    Every fact, source, pending item, hold, session record and eval row that
    concerns a project shall carry that project's project_id, and every
    change_rows entry recording a write to such a row carries the same
    project_id, so selecting by project_id returns everything about the
    project, its history included.
  priority: must
  stability: evolving
- id: ontic.platform.instances_local
  statement: >-
    The instances table shall hold one row with self true for this host,
    named and with the domains its instance config gives
    (ontic.platform.instance_config): homebox serves work and personal. Every
    project and node carries a home_instance_id naming that row, and
    Ontic.Instances answers local for every project (locality/1 and
    local?/1). Ontic.Instances.reconcile!/0, which the seeds run at every
    migrate, writes the row on a fresh database under the config's id, and
    makes an existing self row's name, host and domains match the config
    through an upsert on the one-self index, keeping its id; a row that
    already matches is left alone, so a second run writes nothing.
    Ontic.Instances.local!/0 reconciles once per boot and keeps the row in
    :persistent_term, so later reads run no query; tests read the row each
    time.
  priority: must
  stability: evolving
- id: ontic.platform.instance_config
  statement: >-
    Ontic.Instances.Config shall describe this host from two files: the
    dotfiles' fleet-host-alias (its first line names the host; a
    missing or blank file, or one holding --, falls back to the short
    hostname) and the instance file under the config root, a JSON object with id (the
    UUID of the host's instances row), domains, seed_set (home, work or
    starter), enabled_harnesses (default all four, ontic.platform.enabled_harnesses
    says what it still decides), tailnet_opt_in,
    pg_port (default 5432), browser_port (4848), agent_port (4849) and
    default_domain_focus (all; only older releases read it) and lifetime
    (lasting, or temporary, ontic.platform.temporary_machine). In :prod
    config/runtime.exs reads both at boot and stops with a message naming
    the instance file when it is missing or wrong; :dev and :test read
    config :ontic, Ontic.Instances.Config over a home host's defaults.
    Ontic.Instances exposes name/0, local_domains/0, seed_set/0,
    starter?/0 and work_default?/0 from it.
    Ontic.Instances.setup_command/0 selects the owner recovery command by
    runtime mode. Public development checkouts and launcher installations
    use different commands even though both use starter seeds. Only a starter
    release with a nonempty ONTIC_LOCAL_DATABASE uses launcher setup.
    Other releases keep the host command and ontic_prod. The boot drives
    the Health shims, the default bw boards (only
    those of a domain the host serves), the Grok launch path (only when
    Grok is enabled) and the nightly backup's pg_dump port from it. Before
    staging, bin/ontic-ship and a follower's ship write the instance file
    once when it is missing, keeping the id of ontic_prod's self row, with
    work and personal, the home seed set and every harness; with no file
    and no self row they stop with nothing built.
  priority: must
  stability: evolving
- id: ontic.platform.host_file
  statement: >-
    Values private to one machine shall come from host.json beside its instance
    file, never from the build, so one public build serves every machine.
    config/runtime.exs reads it once at start with Ontic.Compat.HostFile. Each
    key replaces the function of the same name in Ontic.Compat.HostDefaults, a
    missing key or a missing file keeps the public default, and no module reads
    HostDefaults while it compiles. A file that cannot be read, is not JSON or
    holds a value of the wrong shape shall never stop the start. Ontic then
    runs on the last file that worked, which it keeps as host.json.good in the
    state folder with mode 600, or on the public defaults when there is none.
    A key it does not know is left out. Home names the file and what is wrong
    until a start reads a good one. Every kind of install takes its repo
    folders, work rules, work owners and ticket boards from it, a starter too,
    which adds those boards to the personal ones in ONTIC_BW_BOARDS. A board
    keeps the domain written there, whatever domains the instance file names.
    A path there
    starts at the home folder unless it is absolute, and ONTIC_REPOS_ROOTS still
    wins for the folders.
  priority: must
  stability: evolving
- id: ontic.platform.temporary_machines_rest
  statement: >-
    Temporary machines rest. The app setting temporary_machines is off in every release, and
    no page turns it on. While it is off no machine counts as temporary and none keeps
    copies, whatever its instance file, its settings or a link's entry say
    (Ontic.Instances.temporary_machines?/0). No page shows the switch Temporary, the box
    Keep copies, Prepare for teardown, Retire or the line Copies. A run with a linked machine
    takes only what was used there, and nothing is copied or checked. What the other
    requirements of temporary machines say counts while it is on, as in the tests.
  priority: must
  stability: evolving
- id: ontic.platform.temporary_machine
  statement: >-
    The owner marks a machine they will delete as temporary, and lets a machine
    that stays keep its copies (ontic.platform.copy_switches). Both are
    off until the owner sets them. A machine that is
    temporary itself keeps no copies. Each machine tells the other one in the
    header x-ontic-keeps-copies, yes or no, wherever x-ontic-serves goes
    (ontic.domains.req.uneven_link), whether it keeps copies for it, and one
    that has not said it, as an older Ontic, keeps none.
    Ontic.Fleet.Copies.keepers/0 names, on a temporary machine, the linked
    machines that keep each domain it serves, by the domains that both entries
    of the link have, and uncovered/0 the domains that none keeps. A machine
    that is away still counts, one whose link is off does not.
- id: ontic.platform.copy_receipts
  statement: >-
    The machine that keeps the copies of a temporary one takes them over the
    link it opens, with Ontic.Fleet.Copies.Pull.run/1, for each kind of record
    that both know (Ontic.Fleet.Copies.Kind). ontic.platform.copy_runs says
    when, and names the kinds. It asks POST /peer/v1/operator/copies/waiting for
    the next records without its receipt, at most 200 of one kind and 4 MB,
    each with its key, version, domain, JSON text and the sha256 of that text.
    It refuses a batch with a text that does not match or a domain that the
    two entries of the link do not share, and stores nothing of it. It stores a
    batch in kept_copies, waits until the disk has it
    (Ontic.Repo.Dialect.flush!/1), and only then sends kind, key, version and
    sha256 of each to POST /peer/v1/operator/copies/receipts. The temporary
    machine keeps these in copy_receipts, by the machine that sent them, and a
    record whose version has no receipt waits again. So no position is kept,
    a run that breaks off loses nothing, and a record that comes twice changes
    nothing. Both routes answer 409 unless this machine is temporary and the
    asking one said that it keeps its copies. A receipt for a record that is
    not here in the link's domains counts for nothing. Nothing deletes a kept
    copy by itself. An older Ontic is not asked.
  priority: must
  stability: evolving
- id: ontic.platform.copy_runs
  statement: >-
    Ontic.Fleet.Copies.Runner starts a run (Ontic.Fleet.Copies.Run) of
    ontic.platform.copy_receipts, and then of ontic.platform.copy_files_run, when
    a link that this machine opens comes up, when the other machine says over
    its event stream that it has something new, and once an hour. One run goes
    at a time. One that fails is a line in the log and starts again after a
    minute, then after twice as long each time up to an hour. A run with a
    machine whose copies are not kept here takes only what was used there
    (ontic.usage.linked). A temporary machine
    sends the event copies about 10 seconds after the first of a burst of
    changes, and any other machine sends none. The kinds are those of
    ontic.platform.copy_records.
  priority: must
  stability: evolving
- id: ontic.platform.copy_records
  statement: >-
    A temporary machine gives these kinds of record, and those of
    ontic.platform.copy_more_records. thread has the title, description,
    project, agent, picks, pin and settled mark of each thread. session has the program's
    own id of the conversation, which names its transcript, with its thread, parents and
    what it ran on, but no answer in a council, no last output of a failed program and no
    use. turn_use has each finished turn: its session, number, times, who began it, its
    step list, tool counts, stop reason with its words and the use the program reported.
    hold has each decided hold with what was asked and the answer. artifact_record has the
    name, place and project of each artifact and the sessions that made it. No message of
    a conversation is in them. Projects go along with id, slug, name and repository. A
    record that changes, or turns personal, goes again. A thread is personal also when
    one of its sessions was, a session, hold or artifact also when its project is, and a
    message to the other domain always. What says no domain counts as personal where the
    machine has both, so none is left out unseen. While one of them waits, the machine is
    not safe to tear down. When the machine that keeps copies asks for fewer kinds, as an
    older Ontic does, the check says to update it first.
  priority: must
  stability: evolving
- id: ontic.platform.copy_more_records
  statement: >-
    A temporary machine also gives checkpoint, the summary kept of a session, which
    Antigravity and Grok go on from; worker, with its ticket, branch, pull request and
    how it ended, but not the log of its setup; swarm with its members, and swarm_post
    for each post on its board. hold also has each version of a draft's text and the
    receipt of whoever delivered it, and turn_use the facts the turn cited, each with the
    digest of the version it was given. fact has each fact that belongs to no project, with
    what it is about, its value, its sources and how it ended, since facts of a project go
    between linked machines by themselves. Who made an artifact is in artifact_record alone.
    Recall on the other machine does not find such a copy, and the page says so. A fact is
    personal when what it is about or points to is. The rules are those of
    ontic.platform.copy_records: a checkpoint or a worker is personal also when its
    session or project is, and a post when its swarm is.
  priority: must
  stability: evolving
- id: ontic.platform.copy_transcripts
  statement: >-
    Ontic.Fleet.Copies.FilePull.run/2 takes one Claude, Codex, Antigravity
    or Grok transcript of a temporary machine to the one that keeps its copies.
    ontic.platform.copy_files_run says when. A transcript goes by the program and the program's own id
    (claude:ID), never by a path, and only a file that a session there names,
    or one of ontic.platform.copy_outside_conversations, is found. Antigravity's is transcript_full.jsonl, never its database. When one of its sessions is of a domain the link does not
    have, it is not found. A file is a row of pieces of 4 MiB, each with its
    sha256 (Ontic.Fleet.Copies.Pieces), so its size has no limit. Under POST
    /peer/v1/operator/copies/transcripts, look answers the size and the sha256
    of up to 256 pieces, piece answers one packed with zstd, and receipt takes
    the receipt. The keeping machine asks from its last whole piece on,
    fetches only what it does not have, checks each piece, and puts it under
    copies in its state folder, packed and with mode 600. It then stores the
    list of the pieces in kept_copies, waits until the disk has all of it, and
    only then sends the receipt with the size and the sha256 of the list. A run
    that breaks off goes on with the missing pieces. A file that grows meanwhile
    is copied at the size it had at the start. When a file is shorter, or the
    last whole piece or the beginning of the last one is not as it was, the
    copy stays as it is and the file gets another one beside it, five at most.
    The receipt is of the newest, and later runs go on with that one. After
    five the run ends with an error.
    Ontic.Fleet.Copies.KeptFile.stream!/3 gives the file back and checks each
    piece. Nothing deletes a piece by itself.
  priority: must
  stability: evolving
- id: ontic.platform.copy_files_run
  statement: >-
    After the records a run takes files one at a time, first transcripts
    (ontic.platform.copy_transcripts), then those of ontic.platform.copy_files. POST
    /peer/v1/operator/copies/transcripts/next names the one that waits: of the
    conversations in the link's domains, the one whose session
    changed last, when its file is not as long as its receipt says. So a
    conversation goes after each of its turns, and the older ones follow,
    newest first. One whose turn runs goes at most once an hour. One whose file
    is gone gets the receipt gone, and is looked at again when its session
    changes. A run ends after about 10 seconds and starts again at once, so the
    records of new turns come first. A transcript that cannot be copied is a
    line in the log and is left out until the next hour or until the link opens
    again. After 20 of them the rest of that machine waits as long.
    Under 15 GB free on the disk of the copies a run takes only records, and it
    takes transcripts again from 18 GB on (Ontic.Fleet.Copies.Room). The owner
    gets one report of it, which settles by itself when copying goes on.
  priority: must
  stability: evolving
- id: ontic.platform.copy_session_files
  statement: >-
    After the transcripts a run takes what Claude saved in the folder beside
    one (Ontic.Fleet.Copies.SessionFiles): the transcripts of its subagents,
    the tool results it put in files and its workflows. A file is
    claude-file:ID:NAME, with its place in that folder as the name. The folder
    is looked at once a session of the conversation changed, at most once an
    hour while its turn runs, and a file goes when its size is not what its
    receipt says. Nothing that leads out of the folder is copied. When it holds
    a link or a file with an unusual name, the receipt of the folder says
    closed.
  priority: must
  stability: evolving
- id: ontic.platform.copy_outside_conversations
  statement: >-
    Conversations that no session of Ontic names, such as ones run in a
    terminal or a subagent of Codex with a file of its own, are copied like the
    others, with what Claude saved beside them (Ontic.Fleet.Copies.Outside).
    They are found in the folders of the programs' logins, go after those of
    sessions, and are looked at once an hour. One goes only over a link that has
    its domain, and the domain is never guessed
    (Ontic.Fleet.Copies.OutsideDomain). It is what the owner picked for its
    folder or one above, else the one domain of the machine, else that of the
    session that started it, else what a board, a path rule, a project or the
    sessions of its folder say. When these differ among themselves or from the
    login, or say nothing, its receipt says unknown and it stays. Outside.unknown/0
    lists such places with the reason, the number of conversations and their
    size. OutsideDomain.pick!/2 keeps the owner's pick, and they go with the next
    run.
  priority: must
  stability: evolving
- id: ontic.platform.copy_files
  statement: >-
    After what belongs to a conversation a run takes the local artifacts of threads, then
    what their widgets and charts were drawn from
    (ontic.artifacts.kept_inputs), then their attachments, with the routes, pieces and receipts of
    ontic.platform.copy_transcripts (Ontic.Fleet.Copies.Files). The asking
    machine names the kinds it knows, and one that names none gets transcripts
    alone. What a widget was drawn from is part:SESSION:NAME, with the domain of
    its session. It never changes and goes once. The other two go by the sha256
    of their content, so each goes once too and nothing takes the place of an
    older one. An attachment is
    attachment:DOMAIN:THREAD:SHA256.EXT, and the smaller pictures Ontic drew of
    it are left out. An artifact is artifact:NODE:SHA256, for a page, a note or
    a picture that Ontic opens from the disk. It is looked at again when a turn
    made it again, and each content found at a look stays. A file over 32 MiB,
    one that is gone, and an artifact in a place that can hold credentials, of
    another type, or personal in a work thread, are not copied. The receipt
    says large, gone or closed.
  priority: must
  stability: evolving
- id: ontic.platform.copy_check
  statement: >-
    Ontic.Fleet.Copies.Check says on a temporary machine whether a machine that
    stays has everything, by content and not by earlier receipts. Nothing
    starts it by itself. It lists every file (Ontic.Fleet.Copies.Inventory) and
    reads each one whole, one at a time and with a pause as long as each piece
    took. One that did not change since is not read again in the same check.
    Each machine that keeps copies asks POST /peer/v1/operator/copies/check at
    the end of a run, reads its copies again, and answers with the key and
    sha256 of those that are whole, for about 10 seconds a run. A record it
    lacks loses its receipt and waits again. A file whose content no such
    machine has is named by transcripts/next with whole, and then all its
    pieces are compared. A file it could not copy it names with why at
    copies/failed. status/0 lists the files as they are at that moment. It is
    copying while a file or a record is on no machine that has its domain, or a
    machine has not answered, with how much was read and what is left. A machine
    with copies that did not say yet whether it keeps them, as in the first seconds
    after a start, counts as one that has not answered. It is
    would_lose when the rest cannot be copied, and names each with the reason:
    large, closed, unknown (no domain), uncovered (no machine keeps that
    domain), failed, or lost_there, a copy that is gone while its file here is
    too. Else it is safe. Files that were gone here before they were copied are
    listed apart and do not count, since ending the machine loses nothing of
    them. The check deletes nothing and ends no machine.
  priority: must
  stability: evolving
- id: ontic.platform.copy_preparing
  statement: >-
    Only on a machine marked as temporary, Ontic.Fleet.Copies.Preparing.start/0
    prepares it for its end, and only the owner calls it. Until stop/0 nothing new
    starts there, in the same way as before an update (Ontic.Ops.Quiet.draining?/0):
    turns, launches, helpers, queued workers, watches, schedules and flows wait, and
    go on by themselves within seconds after stop/0. Turns that run go on to their
    end, and the owner can answer what they ask, which an update does not allow.
    What the owner reads meanwhile says that the machine is being prepared, not that
    it updates. A file in the state folder holds it, so it goes on after a restart,
    and the check (ontic.platform.copy_check) starts again by itself.
  priority: must
  stability: evolving
- id: ontic.platform.copy_antigravity_stores
  statement: >-
    Antigravity has a SQLite file for each conversation and writes to it all the
    time. So only while a temporary machine is prepared
    (ontic.platform.copy_preparing) are these copied
    (Ontic.Fleet.Copies.AntigravityStores), under store:ID. The check makes a clean
    copy of each with SQLite's own backup in a folder of its own, one at a time,
    once nothing wrote to the database for 30 seconds and no turn of the
    conversation runs, and it is that copy that goes. One written to later is made
    again. The database and its log are only read. One that cannot be copied, also
    for too little free disk space, is would_lose with the reason. Its domain is
    that of its sessions, or what OutsideDomain tells. A conversation that has only
    its database is not listed as gone. Preparing.stop/0 removes the clean copies.
  priority: must
  stability: evolving
- id: ontic.platform.copy_teardown
  statement: >-
    Ontic.Fleet.Copies.Teardown.status/0 says whether a temporary machine that is
    prepared (ontic.platform.copy_preparing) can be torn down. It joins what the
    check says (ontic.platform.copy_check) with what else would end with the
    machine. It is copying while something goes on by itself: turns that run,
    messages on the way to another machine, facts that changed after the last sync
    with a machine that keeps copies, or use that such a machine has not read. That
    machine says with each run how far it read the use (Ontic.Usage.Linked.read_to/1),
    and every turn that ended has to be counted. Then it is would_lose while there
    is something in lost, in groups with a count and words: files nobody copies,
    sessions of a domain that no machine keeps, holds that wait for the owner,
    messages and workers that wait to start, and facts that do not travel, with why. Facts that
    belong to no project are records that are copied, so they are counted as kept.
    A machine that keeps copies and is away is named with when it was last heard.
    Else it is safe. gone counts files that were deleted before they could be
    copied, and they prevent nothing. It only reads.
  priority: must
  stability: evolving
- id: ontic.platform.copy_live
  statement: >-
    Before a temporary machine ends, Ontic.Fleet.Copies.Own names what nobody copies and
    the owner has to move or let go, each kind as one line with a count and names. What
    still runs: timers and watches that are active or paused, routines that are on,
    subscriptions to events that did not end, and those of other machines that this one
    reads with its login. What only it has: projects by slug or
    repository, agents by slug outside such a project, and eval suites with a trial that
    ended by the digest of their folder. A machine that keeps copies says with each run
    which of these it has, in the domains of its link, and until all did the verdict is
    copying. What Ontic sets up by itself on each machine does not count, and nothing that
    ended, so a fresh machine is safe. An agent that is on both is
    named when the digest of its instructions is another one on each. One that Ontic set up
    or that leads a project has a text from Ontic, which another version can have changed, so
    it is named only when the owner changed its instructions after it was made. The page
    says when it is safe that settings, layout and read marks are not kept.
  priority: must
  stability: evolving
- id: ontic.platform.copy_commits
  statement: >-
    Before a temporary machine ends, Ontic.Fleet.Copies.Commits names what only its
    Git checkouts have: branches with commits that origin does not have as of the
    last fetch or push from there, worktrees with changes that are not committed,
    and stashes. A branch whose pull request merged with its last commit is left
    out, and so is one that would change nothing in origin's default branch. It
    looks in the repos of the catalog, those of the projects, and those that
    sessions ran in. Ontic.Fleet.Copies.Folders names the folders of threads, helpers
    and projects where agents keep files, with their size, unless all files in one are
    copied as artifacts. The check does it in the background, after the files, at most
    once a minute and a tenth of the time. Until the first look the machine is not
    safe, and after it each of these is would_lose. Nothing is pushed, committed or
    changed for it.
  priority: must
  stability: evolving
- id: ontic.platform.copy_switches
  statement: >-
    The owner alone marks a machine as temporary, with a switch on that machine's own
    /instances, and lets another one keep its copies, with a box in the link to it there.
    Both are off until then, count without a restart, and no agent's tool and no frame on
    a linked machine has them. The switch is the workspace setting temporary, and until
    it was used "lifetime" in the instance file counts. The box is accepts_offload in the
    link's entry. It shows only for a machine that says it is temporary, in the header
    x-ontic-temporary wherever x-ontic-serves goes (ontic.domains.req.uneven_link), or
    where it is ticked already. While a machine is prepared or retired the switch does
    not go off and says which button ends that first. Copies that a machine keeps for
    others are named as what would be lost when it is temporary itself.
  priority: must
  stability: evolving
- id: ontic.platform.copy_folders
  statement: >-
    The folders in Ontic's state folder where agents keep files (those of threads,
    helpers and projects, a project's uploads, archive and own ticket board, and chief)
    are one line of what would be lost, with their number and size, and each with the
    title of its thread or helper or the name of its project. Only the owner's tap copies them, all
    or those left ticked, while the machine is prepared. Each goes as one tar archive
    with all its paths (Ontic.Fleet.Copies.FolderArchives), under folder:ROOT/NAME, in
    the domain of its project, else of its thread or session, else personal, and a change in the
    folder makes it again. Left out are folders that a program makes again, such as
    node_modules, and checkouts with a remote, and the list says how many. Those
    checkouts stand among what only Git has, as every other one
    (ontic.platform.copy_commits). A checkout without a remote goes as files, and
    once its folder is picked only the files say what is missing of it. One whose name no
    key can hold cannot be picked and is named in a line of its own. One that
    cannot be packed is would_lose with the reason. The folders are only read, and
    stopping to prepare puts the archives away. The keeping machine takes them only
    while it has room, as every other file (ontic.platform.copy_files_run). It
    was tried with GNU tar. The tar of macOS is tried before a Mac is made temporary.
  priority: must
  stability: evolving
- id: ontic.platform.copy_retire
  statement: >-
    Only the owner retires a temporary machine, and only on the machine that keeps its
    copies, over the link. The temporary one answers after a look at its files and Git
    that began after the tap, and it is retired when nothing would be lost, or when the
    owner ticked every line that would be: each by what it is, its count, all its
    names, and a branch by its last commit. Else it says what is new. It keeps by which machine and when, and goes on to
    start nothing new. Then Ontic.Fleet.Copies.Retire.keep/2 writes retired_at here and
    switches the link off in its entry, both or none, so a second tap ends what a broken
    one began. Off is both ways: that machine and its agents may do nothing here. The entry keeps
    what they could do as before_off, and the link's sheet ticks it again together with the
    connection, either way. Nothing is deleted on either side. The link switched on again undoes it,
    and the next run tells the temporary machine. Keep using it on that machine's own
    page undoes it there and leaves the link as it is. Retired machines stand on
    /instances in a list of their own, folded, each with how many of its sessions are kept
    (#retired-machines), and See usage, which opens Spend by machine for all time. The other lists of machines, the sidebar and the choice of a Host
    leave them out. A retired machine whose link is removed stays in that list.
  priority: must
  stability: evolving
- id: ontic.platform.copy_archive
  statement: >-
    Once a machine is retired, Ontic.Fleet.Copies.Archive.put/1 makes its threads on the
    machine that keeps its copies, from the records kept there, with their titles, projects,
    pins and sessions. Each has the state kept and the machine's name in its away. One that is
    not pinned is settled. A project counts only when its domain is the record's too. A thread
    that is at home here keeps its row, and one that had moved here is not made twice. No turns are
    made, since their use is counted already. Nothing starts or moves in such a thread. Its
    conversation is unpacked from the copy when somebody reads it, with each piece checked, and
    the unpacked file goes after a week without a reader. In place of the message field its page
    says which machine it is from and what Continue takes along: the whole conversation, or only
    a summary, or nothing. Continue makes one new thread as a move does, with the file where
    Claude, Codex or Antigravity finds it, and never over a database of Antigravity that is there. The
    kept thread then leads to it. An artifact that one of these threads made is one here too. Its
    file, and what a widget was drawn from, is unpacked from the newest copy when it is opened, and
    without a copy it says that it cannot be read, since its path can be another file here. Once the link is on again, the threads made here are archived,
    the lists of archived threads leave them out, and their artifacts are put away.
  priority: must
  stability: evolving
- id: ontic.platform.copy_keep_status
  statement: >-
    `ontic keep status` prints what Ontic.Fleet.Copies.Teardown says, from GET /ops/keep
    behind the ops key, for a script that tears the machine down. It ends with 0 when
    the machine is safe to tear down, 2 when something would be lost, and 1 else, also
    when the machine is not being prepared or Ontic does not answer. With --wait it
    asks every 5 seconds while it is copying, prints what changed, and goes on over a
    restart of Ontic for up to 10 minutes. It sends the time it began, and no look at Git
    that began before counts, so it ends with 0 or 2 only after a later one, also without
    --wait. Safe says that files Git ignores were not looked at. It changes nothing.
  priority: must
  stability: evolving
- id: ontic.platform.peer_registry
  statement: >-
    Ontic.Instances shall read the other machines the owner runs Ontic on
    from peers.json in the config directory (Ontic.Paths.config_dir/0), a
    JSON array kept at mode 600 that holds no secret, each entry with
    name, ssh_target (none needed when enabled is false), remote_port
    (default 4849), ssh_key_path,
    allowed_domains (work, personal or both), enabled (default true),
    they_connect (default false) and may_call_here (default true).
    they_connect beside enabled false names a machine that connects to this
    one and that this one cannot reach (ontic.platform.open_line); an older
    release ignores it and reads the entry as switched off. may_call_here false means that this machine calls the
    peer and the peer never calls this machine: it still shows the peer's
    threads, waiting items and workers and sends it messages and actions,
    but refuses its owner's calls (ontic.access.req.peer_bearer), asks it for
    no sessions (ontic.repo_backfill.peer_pull). may_write_here, may_ask_here and
    may_start_here say what that machine's agents may do here
    (ontic.access.req.peer_agent_acts), each as may_call_here when missing
    from an entry, and false for a machine the file does not list.
    With writing off this machine pulls none of its messages
    (ontic.tools.remote_messages) and puts none of its words into a notice
    that wakes an agent (ontic.tools.remote_workers). spillover_here (default
    false) says whether its work may come here by itself
    (ontic.workers.admission). may_terminal_here says whether the
    owner on that machine may open and use the terminals here. Without it they
    may where that machine may call here and may start work here or manages this
    one (ontic.decision.terminals_need_no_setup). A false counts only with
    terminals_off true beside it, since the first builds stored one unasked. A
    save of the link's sheet writes them only when the owner ticked or unticked
    its box.
    Ontic.Instances.may_call_here?/1 reads the file on each use, and
    answers false while the file cannot be read or for a refused entry.
    A missing file is no peers. An entry whose name is not lowercase
    letters, digits and single dashes (so -- is refused), repeats an
    earlier name or takes this machine's name, or whose other fields are
    wrong, is refused with its reason and the rest load; a file other
    users can read loads with a warning. load_peers/0, which
    Ontic.Fleet.Store runs once after boot when background work runs,
    gives each peer an instances row with self false, its name and its
    allowed domains, updates a row whose domains changed in place, drops
    the row of a machine the file no longer lists unless a project or
    node names it, never writes the self row, and makes the fleet store
    hold exactly the listed peers. The instances table keeps its columns;
    there is no migration.
  priority: must
  stability: evolving
- id: ontic.platform.host_files
  statement: >-
    Ontic.HostFiles shall write each config file a settings page changes:
    whole or not at all, with mode 600, through a link to the file behind it,
    and with the version before it kept beside it as <name>.bak. A JSON file
    keeps the keys the page does not know, and one that is not valid stays as
    it is and says so. No error and no log line holds what a file holds.
  priority: must
  stability: evolving
- id: ontic.platform.github_accounts
  statement: >-
    Ontic.GithubAccounts shall answer which GitHub account reads each domain's
    repos: the name the owner saved on /instances, in github_work_account or
    github_personal_account in the config directory, before the one this
    machine was set up with. It is read on every use, so a change needs no
    restart. The sheet (OnticWeb.InstancesLive.GithubSheet) says whether gh is
    signed in to each account, saves one that is not, and starts the sign-in
    (ontic.platform.sign_ins). The token stays with gh. The settings of a linked
    machine have the same sheet (OnticWeb.LinkedGithub, POST
    /peer/v1/operator/settings/github), for the operator key alone and for the
    domains its link serves. A name that changed there since is not written
    over. One gh at a time is asked for the token of an account, and it has 15
    seconds, since gh can renew a login meanwhile.
  priority: must
  stability: evolving
- id: ontic.platform.sign_ins
  statement: >-
    Ontic.SignIns shall run the sign-in of a program on the machine it is for,
    when the owner starts it on a page there or over a link. It starts only a
    command of its own list, and no page and no link sends one. One sign-in runs
    at a time. It ends when the program is through, when the owner cancels it or
    after 10 minutes, and goes on when the page closes, which shows where it
    stands when it opens again. A page gets the program's link and one-time code
    and nothing else of what the program writes. The link shows only when it is
    https and leads to a host on the program's list, checked on both sides, else
    the sign-in ends and the page says that Ontic could not read the link. No
    log, snapshot or crash report holds what the program writes. gh gives the
    place of its plain commands to the account that signs in, so Ontic reads
    which one had it before and switches back to it after a sign-in that
    worked, since agents run gh. Without one before, the new one stays. A switch
    back that fails is said on the page with both names. No tool of an
    agent starts one.
  priority: must
  stability: evolving
- id: ontic.platform.local_mcp_servers
  statement: >-
    The signed-in owner shall add, change and remove a local MCP server on
    /instances?tab=mcp, under Local MCP servers. Its sheet
    (OnticWeb.InstancesLive.McpServerSheet) takes a name, a command or a
    loopback address and the domains whose agents may use it, asks the server
    for its tools, and saves the ones the owner ticks as reads with their
    schemas. A tool the server marks read-only starts ticked, and one that
    sends something can't be ticked. Ontic.Mcp.Servers keeps them in
    mcp_servers.json in the config directory, keeps the keys it does not know,
    and Ontic.Mcp.Mounts reads that file on every use, over the application
    setting, so a change needs no restart. Remove offers Undo. A file that is
    not valid gives agents nothing and the page says so.
  priority: must
  stability: evolving
- id: ontic.platform.peer_links
  statement: >-
    The signed-in owner shall link, change and unlink a machine on
    /instances, with no terminal but for one command. Link a machine, and
    Change this link in a machine's drawer, open a sheet
    (OnticWeb.InstancesLive.LinkSheet) with its name, the shared key, whether
    it may connect here, what its agents may do here (write, read threads and read and
    change memory, start workers and threads, each picked by itself, and all three turned with
    whether it may connect, so nothing stays allowed unseen), whether this
    machine connects to it, its SSH address,
    key file and port, and what it may see. While its agents may start workers
    here, one more box, off by default, lets its work come here by itself
    (spillover_here, ontic.workers.admission). A link for one domain also
    says how much it sees of the projects that the owner shares with it
    (shared_projects, ontic.access.req.shared_project). While
    terminals are on, Allow terminals here lets the owner on that
    machine use the terminals here (may_terminal_here,
    ontic.access.req.linked_socket), with words that a terminal reaches all
    that the account can. Until the owner ticks or unticks it, it is on while
    that machine may start work here or manages this one. It goes off with the
    right to connect, and one the owner unticked does not come back with it. While New links
    start with every right is off on /settings/safety, the form for a new link has nothing ticked
    that the machine may do or see here, and no tick brings another right with it, on a link that
    is there already too: letting it connect ticks nothing for its agents, a second domain does
    not let it manage this machine, and terminals that are not on are saved as a no until the
    owner ticks them. What a link may do already stays. The box stands in the setup frame of a machine that
    manages this one too, since that one can run commands here already. An agent
    sets it only with machine.switches (ontic.tools.machine_switches).
    Ontic.Fleet.Links writes
    peers.json and the operator key, derives an agent key from the shared key
    for each domain that machine may see and for no other, so one key typed on
    both machines makes them match, makes
    the link's own SSH key when its file is missing, and reconnects at once.
    A machine this one does not connect to needs no SSH address. Make a key
    makes one in the browser. A saved key never shows again. After a new link
    the sheet shows the one command that lets the SSH key open the peer's
    agent port and nothing else. A domain that is unticked loses its agent key
    here for good, its kept copy too, and one that is ticked gets its key from
    the shared one. The sheet says which keys the link has, and on a change
    what to do on the other machine. Unlink removes the entry and its keys,
    so that machine can no longer call here, and offers Undo. No agent and no
    other machine can use the sheet.
  priority: must
  stability: evolving
- id: ontic.platform.fleet_store
  statement: >-
    Ontic.Fleet.Store shall own three public ETS tables: :ontic_fleet, a
    set read with read_concurrency holding one entry per configured peer
    (its config, its instances row id, last_seen_at and status, offline
    until a transport reaches it, then online, offline, auth_error or
    degraded with its last snapshot, failure and when it began; reloading
    peers.json keeps what the peer's process learned and the later
    last_seen_at), :ontic_fleet_idem, idempotency
    keys that answer for 10 minutes and are swept each minute, and
    :ontic_fleet_pages, the newest page of a peer's thread
    (ontic.web.threads.req.remote_first_page). Any
    process reads and writes them without a call. Changes that several
    processes make to one peer, or to one kept page, at once are all kept. In :test every entry
    sits under the async test that wrote it (Ontic.Env.async_owner/0), so
    a process outside that test sees none of its peers or keys.
  priority: must
  stability: evolving
- id: ontic.platform.peer_recall
  statement: >-
    GET /peer/v1/agent/recall takes question and repo, or slug, and answers with
    ontic.ontology.req.linked_recall. It takes only the agent keys, and the
    domain is the one of the key that matched.
  priority: must
  stability: evolving
- id: ontic.platform.peer_thread_open
  statement: >-
    Reject a missing or malformed x-ontic-session UUID with 422 before opening a thread or replaying a response.
    A personal peer can send the project slug and domain_only set to true.
    Return the domain in a 409 response without a title, brief or new thread.
    The agent endpoint shall serve POST /peer/v1/agent/threads and GET
    /peer/v1/agent/sessions/:id behind OnticWeb.Peer.PeerAuth with the
    agent scopes only, so the operator key gets 403 and the browser
    endpoint 404. POST opens a project thread here for the calling agent
    through Ontic.ThreadGroups.Open (ontic.tools.thread_open), with the
    caller's domain taken from the key that matched and its machine from
    the verified x-ontic-peer, and keeps the caller's machine, session and
    thread.open on the brief's inbox row. A project in the other domain
    answers 409 with that domain and opens nothing. The answer is kept in
    :ontic_fleet_idem under {:thread_open, machine, idempotency_key}, so
    the same key from the same machine within 10 minutes answers the
    first thread again and opens no second one. Retries that overlap take
    turns: the later one waits for the first and gets its answer, so the
    brief is sent once. GET answers what
    conversations.read answers here, and a work key reads no personal
    session (ontic.tools.remote_conversations).
  priority: must
  stability: evolving
- id: ontic.platform.peer_answers
  statement: >-
    Ontic.Fleet.Answer shall say what an answer of a linked machine means,
    for every client of a peer. 502 and 503 mean that it restarts or is
    away, and no connection means the same. 504 means that no answer came in
    time, so the request may have arrived. What an owner sends to a thread
    there then waits and goes out by itself under the same message id, which
    that machine takes once (ontic.web.threads.req.kept_messages). Any other
    5xx is a fault over there. An annotation or a message of the owner is
    then not sent again by itself, and the words say that it is not known
    whether it arrived. No status is shown as a bare number. A 503 with words
    of its own answers a read with those words. The words
    of a refusal or an error name that machine as this one knows it, also when it
    wrote its host name, which its snapshot's instance tells. What an agent or
    a person wrote stays as it is. An answer that is read as a whole has at most
    64 MiB, as it arrives and unpacked (Ontic.Fleet.WholeAnswer). A longer one
    reads as a refusal whose words name that limit.
  priority: must
  stability: evolving
- id: ontic.platform.fleet_transport
  statement: >-
    Ontic.Fleet.Transport shall be the behaviour every channel to a peer
    implements (open, close, req_options, handle_message), chosen by
    config :ontic, Ontic.Fleet, transport:, with a stub reaching Req.Test
    in CI. Ontic.Fleet.Transport.SshTunnel runs ssh -N -T -L
    <socket>:127.0.0.1:<remote_port> <ssh_target> under erlexec with
    [:kill_group, {:group, 0}, :stderr, :monitor], with the peer's
    mandatory ssh_key_path, IdentitiesOnly=yes, IdentityAgent=none,
    BatchMode=yes and ExitOnForwardFailure=yes; a peer with no key file
    is an auth_error and ssh never runs. The socket is
    /tmp/ontic-<uid>/p-<hash>-<gen>.sock, under 80 bytes, in a folder of
    mode 0700 that must belong to the user, bound with mask 0177. That of
    a tunnel for a single call (Ontic.Fleet.AgentRpc) starts with c-, so
    it takes no other one's place and no other call uses it.
    Closing it stops ssh's whole process group and removes the socket.
    Calls go through the Ontic.Fleet.Finch pool (2 s connect, 3 s
    receive, 10 s for the snapshot, no retry, compressed answers) and the event stream through
    Ontic.Fleet.StreamFinch (45 s receive). A pool ends after 60 s without
    a call. ssh's stderr sorts a
    failure into auth_error (a refused key or forward, a changed host
    key) or offline. Ontic.Tools.Thread.secret?/1 refuses any path under
    /tmp/ontic-.
  priority: must
  stability: evolving
- id: ontic.platform.fleet_peer
  statement: >-
    Ontic.Fleet.Manager shall keep one Ontic.Fleet.Peer under
    Ontic.Fleet.PeerSupervisor per enabled peer once background work
    starts. Peer requests use a loopback Host through the SSH tunnel.
    A peer opens its channel, follows GET /peer/v1/events and
    reads GET /peer/v1/snapshot on ready and on each invalidate, one read
    at a time: ticks during a read ask for exactly one more read after
    it. A read that takes over 10 s drops no channel: while the stream is open
    an online peer stays online with its last snapshot. After a read that
    failed the next one waits out the backoff, and an invalidate does not
    hurry it. A peer that was not read yet is degraded after such a read.
    An artifacts event asks for no snapshot: the pages that show
    artifacts of that machine hear it (Peer.artifacts_topic/0), and so
    they do after each ready. A snapshot over 256 KiB unpacked, or one it cannot
    read, makes it
    degraded; a 401 or 403 makes it auth_error at once. A channel that
    drops after the peer was online keeps it online for a 30 s grace
    window while it reconnects, so a restart inside the window shows
    nothing. A peer whose open stream brings nothing for 35 s, two missed
    heartbeats, is offline at once. Reconnects wait 2, 5, 15, 30, then
    60 s. Each snapshot updates the store's last_seen_at, and a peer that
    goes out of reach leaves there when it last sent anything, a heartbeat
    included; instances.last_seen_at is written at most every 5 minutes. It broadcasts {:fleet_changed, name, kind}
    on the fleet topic only, never on attention. Check now and Retry
    (Ontic.Fleet.Manager.check_now/1) read peers.json again and have the
    peer read peers/<peer>.key again and reconnect now. A snapshot read
    under the Work or Personal domain focus asks for that domain alone
    (GET /peer/v1/snapshot?domains=work or ?domains=personal, from
    Ontic.Fleet.Peer.snapshot_domains/1), and under All for everything;
    a focus change reads the snapshot again at once, so a work host keeps
    a two-domain peer's personal rows out of memory until the owner switches
    (ontic.domains.req.peer_domains). Ontic.Fleet.Peer.stream/1 gives
    the request a live thread's stream goes out on, the stream channel.
  priority: must
  stability: evolving
- id: ontic.platform.database_gone
  statement: >-
    Ontic.Repo.Watch shall know when this machine's own Postgres does not
    answer, without asking it while all is well: the pool tells it of each
    connection that opens or closes. With none open for 10 s and one query
    that fails, Watch.gone_since/0 gives the time and {:database, :gone}
    goes out; the first connection that opens takes both back. A shorter
    pause, a busy pool and a stop of Ontic say nothing. While it is gone,
    open pages say in #reconnect-banner that nothing can be saved, GET /up
    answers 503 with the word database, the peer event stream sends
    database with gone_since, and every other peer request gets 503 with
    x-ontic-database: gone and a sentence. The reading machine then shows
    Database down with that sentence and the time, in the machine strip,
    on /instances and where it says why a machine cannot act, and does not
    call it offline. Back, the stream sends an empty database event and
    ready, so the reader reads again at once. Nothing is written to a
    database for it. A SQLite build runs no watch.
  priority: must
  stability: evolving
- id: ontic.platform.database_started_again
  statement: >-
    When Ontic.Repo.Watch has said for 30 s that the database is gone,
    Ontic.Repo.StartAgain shall try once to start it: only the managed
    Postgres of local/install.json, only when pg_ctl status says that no
    server runs on its folder, only when its ontic.conf names the socket and
    port of Ontic.Repo, and never once Ontic stops, after ontic stop, or
    when the bin/ontic that started this Ontic no longer runs. It reads no folder from
    the environment. It is never a loop. When the start fails, when the
    server runs and still does not answer, or when the database goes again
    within 10 minutes of such a start, Watch.needs_hand?/0 is true and the
    notice says here and on linked machines that it needs a hand. When it
    worked the owner gets one report on Home with both times. A stop of
    Ontic waits for a start that runs, so bin/ontic finds the server by its
    folder and stops it.
  priority: must
  stability: evolving
- id: ontic.platform.restart_storm
  statement: >-
    Each start of Ontic goes into boot_history.json in the state folder with
    its time and its build, the release's sha and build time. Three starts in
    10 minutes, all on the build that ran before them, are a restart storm:
    /healthz's restart_storm reads degraded, and the owner gets one report with
    the times (Ontic.Runtime.Recovery.Report.tell_storm/1), and another only
    after an hour without one. A deploy, an update and a rollback start another
    build, so there is no storm while such a switch lies in those 10 minutes,
    also when the new build fails and starts again. The first start on a
    machine and a development server, which has no build, make none. A recovery
    notice says how often Ontic restarted in the last hour, updates included.
  priority: must
  stability: evolving
- id: ontic.platform.stop_in_seconds
  statement: >-
    A stop of Ontic shall end by itself in a few seconds, also with live
    sessions and linked machines. Each session asks its agent program to end,
    which then has three seconds to save its conversation. Once Ontic's own
    processes are gone, Ontic.Ops.LastChildren waits until every outside
    command has ended, at most 6 seconds, since erlexec's helper program
    otherwise holds the stop up for ten. The wait is over as soon as the last
    one is gone. Each web server first takes no new connection, then ends its
    streams to linked machines in full, which read that as a restart, and
    closes what is still open after 2 seconds. The systemd unit bin/ontic writes
    has KillMode=mixed, so a stop reaches the launcher alone, which ends Ontic
    first and its Postgres after that. ontic start writes the unit, and an
    update does not.
  priority: must
  stability: evolving
- id: ontic.platform.low_disk
  statement: >-
    Ontic.Ops.DiskWatch shall read once a minute the disks that hold Ontic's
    state folder, its database when that runs on this machine, and its
    worktrees. When one has less than a tenth of its size free, and less than
    5 GB, the owner gets one report that names where the disk is mounted, the
    free space and the size. It stays one report, also across a restart, until
    the disk has one and a half times that limit free again. Then a new fall
    raises a new one. Volumes of one macOS container are one disk. For a
    worktree that is gone it reads the nearest folder above it. A reading
    that fails or gives no answer in 5 seconds says nothing, stops nothing and
    is tried again a minute later. While one is low, the machine answers busy to
    work from a linked one that did not name it (ontic.workers.admission).
  priority: must
  stability: evolving
- id: ontic.platform.fleet_restarting
  statement: >-
    An Ontic that stops in order shall tell the linked machines before its links close, and they
    shall say that it is restarting where they would call it offline (Ontic.Fleet.Restarting).
    GET /peer/v1/events sends the event restarting, which an older reader leaves alone, and
    each Ontic.Fleet.Peer posts to /peer/v1/restarting on the machine it connects to when
    that one has the step restarting (Ontic.Fleet.Protocol). The stop waits for neither. The 30 s
    grace window stays, so a short restart shows nothing. After it the Machines page, Home,
    the sidebar and Cmd+K say restarting, with no failure to diagnose. A machine that only connects
    to this one says so in place of Not connected. This ends when the machine's stream says
    ready or it opens its stream here again, and 10 minutes after it was said at most. Then
    the machine reads Offline, with why. A refused key and a database that does not answer show at once.
  priority: must
  stability: evolving
- id: ontic.platform.fleet_reason
  statement: >-
    The store shall keep the last line ssh gave when a peer's tunnel fails, and
    Ontic.Fleet.SshWords shall say it in plain words on the Machines page, in the
    linked thread's Offline strip and where a start or a message to that machine
    fails. On a Mac, "No route to host" and an unknown name that ends in .local
    read the same whether the machine is off or macOS keeps Ontic off the local
    network, so the words name both and say where to allow it: System Settings,
    Privacy & Security, Local Network. A line it does not know reads as that the machine does not
    answer, and one about a key stays. The Operator gets the line as ssh wrote it.
  priority: must
  stability: evolving
- id: ontic.platform.open_line
  statement: >-
    A machine that this one cannot open a connection to shall still answer reads
    here, over the event stream it holds open (Ontic.Fleet.Line). Its peer process
    names the kinds it answers in GET /peer/v1/events?asks= and its Operator in
    ?operator= (ontic.tools.operator_address), the id of its machine in ?id=
    (ontic.access.req.machine_names) and the number of its Ontic in ?protocol=
    (ontic.access.req.peer_protocol_version), and an agent's call to
    /threads, /sessions/:id, /waiting, /worker-sessions, /sessions, /usage,
    /workers/read or /workers/status without a start_id
    (Ontic.Fleet.AgentRpc) then goes out as an ask event with
    an id, a kind, a domain and the parameters. The owner's /tickets asks for tickets the
    same way (ontic.web.shell.req.linked_tickets), Cmd+K for what was said
    (ontic.web.shell.req.palette_linked_messages), and no agent's call does. A card that offers an
    update or a move to a machine whose snapshot is not read, since that one has may_call_here
    false, asks it for its id, its protocol number, its updates and its projects of one domain
    (Ontic.Fleet.Asked, OnticWeb.Peer.Brief), and keeps none of it. The same answer says whether a
    chief of staff works there (ontic.agents.chief_rest). A start, a stop and a message have no
    kind and are never asked. The peer process there reads in a process of its own, at
    most 8 at a time and 30 s each, refuses in words past either limit,
    and sends the answer to POST /peer/v1/answers/:id, which takes
    the operator key and hands it to the asking process only when the asked machine
    sends it and that process still waits. Before it reads, the answering machine checks
    that its entry for the asking one is on, that agents there may ask here
    (ontic.access.req.peer_agent_acts) and that the link serves the domain, and refuses
    in words. A question holds at most 16 KiB and an answer 512 KiB. The newest stream of
    a machine is asked. With none, with a reader that names no such kind and with a stream
    that ends, the call ends at once and says so. AgentRpc uses an open tunnel first, then
    this line, then a new tunnel, and with open_only never a new one. With enabled false
    and they_connect true in its entry no tunnel is started and nothing is pushed: its
    messages wait for its fetch with no try and no error (ontic.tools.remote_messages), a
    start there is refused in words, and Ontic.Instances.peer_statuses/0 gives it as
    online while its stream is open.
  priority: must
  stability: evolving
- id: ontic.platform.line_requests
  statement: >-
    The owner's pages shall read a machine that only connects to this one as they read every
    linked machine, over the event stream it holds open here. Its peer process names the groups
    of routes it answers beside the questions in ?asks= (OnticWeb.Peer.LineRoutes: reads, which are
    the GET routes of the owner's pages as the router has them), and none while its entry for this machine has may_call_here false. Ontic.Fleet.Manager.line_opened/2
    then notes the line in the store (line true), whose readers get it as on (enabled true) while the
    line is open. The owner's own setting stays as it is, and the form of the link shows that one
    (Ontic.Fleet.Store.set_on?/1). It starts its Ontic.Fleet.Peer with
    the transport Ontic.Fleet.Transport.Line, and Manager.sync/1 does so for one that was connected
    before its entry was written. A request goes out as a request event with an id, the
    method, the path, the query, the operator key and two headers. The other machine runs it through
    its own agent endpoint (Ontic.Fleet.LineRequest) under the name of the machine whose stream it
    came on, whatever the event says, so the key, may_call_here and the domains of the link are
    checked at each request by the code of a direct one, and the answers are the same. Only a listed
    route goes out and only a listed route runs. The answer comes to POST /peer/v1/line/:id in pieces
    of at most 256 KiB, numbered from 0, packed from 1 KiB on, and only from the machine that was
    asked. What is written while a piece is on its way goes with the next one. A missing piece, a
    broken one and a stream that ends fail the request as a closed connection, and nothing is sent
    again. When nobody waits any more the answer gets 404 and the request ends there. A file is read
    a piece at a time, each once the one before it arrived. The event says how long the asker waits
    (wait_ms). A read that says nothing for that long, and for 60 seconds at most, is ended, answers
    504 in words when nothing went out yet, and gives its place back. At most 16 reads and 32 live
    streams run at once, and past that the answer is 503 in words. Only GET /peer/v1/events and
    GET /peer/v1/operator/threads/:slug/stream count as streams. At most 8 refusals are on their way
    at once, and past that a request hears nothing and its own time limit ends it. A crash report of
    the peer process and a warning name what broke and where, and nothing of what it held. That machine
    fetches its messages, agrees on leads and syncs facts itself, so none of that runs over the line (Ontic.Fleet.Store.opens?/1),
    and a route that is not listed answers in words that it does not work from here yet. While a
    machine's line carries reads alone, its peer process drops from the snapshot what that machine
    says it takes from a tap, and the pages offer nothing that would be refused
    (Ontic.Fleet.Store.reads_only?/1): no message field, switches or acts on a thread, no answer on
    a card, no act on a worker or a row, and no start there. The thread and the card say in one line
    that it is done on that machine. No worker is
    placed there and no old session is copied from there. An older Ontic names no group and stays as
    in ontic.platform.open_line. When a reader comes back with an Ontic that names none, its
    snapshot goes and it counts as its setting says again.
  priority: must
  stability: evolving
- id: ontic.platform.fact_sync
  statement: >-
    Two linked machines shall hold the same facts of a project they share. The machine that
    opened the link runs (Ontic.Fleet.FactSync, one run at a time) and does both directions,
    since the other one may not be able to connect. A run starts when a link opens, about 10
    seconds after the last change of a fact and at least once a minute while facts keep
    changing, once an hour, and when a page asks. A machine tells the ones that follow its
    events about a change with the event facts. A run asks
    POST /peer/v1/operator/facts/compare with no project which domains the other side shares,
    and names only projects of domains that both do. A machine that does not say it is on an
    older Ontic and is skipped. Then the run sends each project's
    identity and one digest over all its facts to the same path. Equal
    digests end it there. Else digests, ids, fetch and push under the same path compare 256
    digests, then the marks of the facts in the buckets that differ, and move what differs in
    batches of 300 facts and 4 MB with a pause after each, over the stream channel and never
    the short one that carries approvals. A digest over the merges of two things goes with each
    comparison. When it differs, both sides exchange them under things before the facts
    (ontic.ontology.req.merges_travel). A machine that names no such digest gets none. Then it compares again, at most four times. What
    still differs stays home on one side. The two digests are remembered, so that difference
    is not worked through again until one of them changes. Each comparison carries how many
    facts stay home on both sides, by reason. So both machines can say how a project stands
    (FactSync.standing/1), which outlives a restart. A machine that only connects here is
    asked with the event facts to run. No position is kept, so a run that
    breaks off costs nothing and the next one finds what is missing. Both sides check for each
    batch that the link serves the project's domain and that the other machine may read
    threads and memory here (may_ask_here). Whether it may call here does not count, since
    the machine that opened the link does both directions. A machine that answers 403 lets
    no facts through, which the project's page says. A project of another domain reads as one that is not here. When
    both machines can open the link, the one whose name comes first runs and answers the other
    409. A machine whose snapshot does not name fact_sync is skipped. A run that fails is one
    line in the log and starts again after a minute, then after twice as long each time up to
    an hour, and at once when the link opens again. An import cannot be taken back, so a
    machine that never took in facts first writes a backup of its database, the way the
    nightly job does, to before-first-facts in the backups folder. Until it is there the
    machine takes in nothing and answers push with 409. When the backup fails it logs one
    line, takes in nothing, and the next run tries again. The sync is on. Config can turn
    it off: then no process runs, the routes answer 404 and the snapshot says false.
  priority: must
  stability: evolving
- id: ontic.platform.fact_sync_match
  statement: >-
    A project shall go between machines as its domain, its repository in lower case
    (ontic.agents.project_repository) and its slug, never as an id. Two projects are the same
    when domain and repository are, or domain and slug when neither has a repository
    (Ontic.Fleet.FactSync.Match). When two projects fit, when only one side has a repository
    or when a repository cannot be read, nothing travels and Match.words/2 says why.
  priority: must
  stability: evolving
- id: ontic.platform.seed_sets
  statement: >-
    Ontic.Ontology.Seeds shall seed this host's seed set. The home set
    seeds the chief of staff, worker, helper, project-manager,
    backfill-extractor, operator and plain agents. When the host defaults
    name a project to seed (Ontic.Instances.Config.host/0), it also seeds
    that project, the project manager that leads it and its handover items.
    The public defaults name none; the tests' name triage and triage-pm. The
    work set seeds the instance row, the profile domains and the kinds, and
    only the worker, helper and project-manager templates, the Operator and the
    plain chat agent a New thread talks to, each on the host's work profile
    (default where the harnesses run without profiles, else work):
    no triage project, no handover items, no chief of staff, no triage-pm
    and no backfill-extractor. The starter set seeds in two phases: phase 1
    writes only the self instance row and neutral ontology vocabulary (kinds
    and link kinds) with no private profile domains, no projects, no handover
    items and no agents (ontic.ontology.req.starter_vocabulary_phase); phase 2
    activates starter agents on the first eligible personal New thread or once the owner chooses an installed
    harness profile (ontic.agents.starter_activation). All three sets write
    only what is missing, so a second run writes nothing, and the Home and
    Work seeded-agent upgrades skip starter installs and any agent the set did
    not seed.
  priority: must
  stability: evolving
- id: ontic.platform.enabled_harnesses
  statement: >-
    A harness is on when its program is installed on this machine and the owner
    did not turn it off (Ontic.Instances.Harnesses). The owner's word, on or
    off, is in the workspace settings under harnesses, set by the switch of each
    harness on /instances?tab=profiles and by no agent. What is installed comes
    from Ontic.HostCatalog's last scan (installed), which a page that offers
    harnesses asks for when it is over 30 seconds old. A shim that finds no
    program behind it (exit 127) is not an installed program. The instance file's
    enabled_harnesses answers only until the first scan has, and what it leaves
    out is not off. A harness that is on only because it was found, with no
    word from the owner, comes last wherever Ontic picks one by itself (the
    default runtime, the first agents, Auto for images, a side chat), and only
    with a login known to work and, on a host with both domains, a mark. Nothing
    new starts on a harness that is off: the refusal says so and where to turn
    it on, an agent's page shows it, and what runs goes on. Only the harnesses
    this host enables
    (Ontic.Instances.enabled_harnesses/0) shall appear where Ontic offers or
    probes a harness: the Runs on grid on /agents/new and /agents/:slug and
    the /workers setup picker list them, plus any harness an existing
    agent already runs on, and the protocol canary (Ontic.Canary
    harnesses/0, its refresher, ship_check/0 and health_field/0) probes and
    reports only enabled harnesses, and /instances draws a canary row only
    for them, so a host without Codex never reads degraded or unchecked for
    Codex.
  priority: must
  stability: evolving
- id: ontic.platform.migration_lint_refuses
  statement: >-
    ontic.lint.migrations shall exit non-zero, naming the migration file, its
    line and the operation, when a migration's change/0 or up/0, or a
    function of the module they call, drops a table or an index (a unique
    one included, since an older release may name it as its ON CONFLICT
    target), removes a column,
    renames a table or column (written inline or bound to a variable),
    changes a column's type, modifies a column without from: naming its old
    type, makes a column NOT NULL without a default (through add on an
    existing table or through modify; default: nil is no default), or runs
    SQL through execute, as a string or a ~s or ~S sigil, that drops a table,
    an index or a column, renames, changes a type, sets NOT NULL or adds a NOT NULL
    column without a default. It exits 0 for migrations that only create
    tables, add nullable or defaulted columns, widen a column (one already
    NOT NULL included) or add indexes, and it ignores down/0 and the
    functions only down/0 calls.
  priority: must
  stability: evolving
- id: ontic.platform.migration_lint_rebuild
  statement: >-
    ontic.lint.migrations shall read priv/repo/migrations and
    priv/sqlite/migrations, and pass dropping table x only when the same
    migration renames new_x to x, which is how SQLite changes a check. It does
    not compare the columns of the two.
  priority: must
  stability: evolving
- id: ontic.platform.migration_delayed_drop
  statement: >-
    A migration whose module carries @delayed_drop with a nonempty release
    name shall pass ontic.lint.migrations despite the refused operations. A
    @delayed_drop with an empty release name is refused like a migration
    without one.
  priority: must
  stability: evolving
- id: ontic.platform.migration_lint_in_precommit
  statement: >-
    mix precommit shall run ontic.lint.migrations over priv/repo/migrations,
    so a refused migration fails CI.
  priority: must
  stability: evolving
- id: ontic.platform.test_hygiene_lint
  statement: >-
    mix precommit and make gates shall run ontic.lint.tests over test/.
    Every precommit test file shall carry a valid subsystem @moduletag
    disjoint from tier tags (:host, :concurrency, :e2e), precommit files
    shall stay at or above 75% async: true with a `# async: false -- <reason>`
    comment on every sync file, tests shall override app config via
    Ontic.TestEnv.put/2 rather than raw Application.put_env(:ontic, ...),
    an async test that does so outside Ontic.DataCase and OnticWeb.ConnCase
    shall call Ontic.TestEnv.mark_async/0, so no other test sees the value,
    async tests shall never call global stop_sessions/0, precommit tests
    shall never call Process.sleep/1 or :timer.sleep/1, and Ontic.Secrets.CLI
    and Ontic.Bw.CLI shall stay confined to their explicit boundary subsystems.
    config/test.exs shall default Ontic.Secrets to Ontic.Secrets.Clean and
    Ontic.Bw to Ontic.Bw.Forbidden, and make gates shall run the precommit
    suite partitioned across parallel BEAMs via bin/ontic-test-partitioned,
    by default two partitions of five concurrent tests each, or eight of
    two on a host with 16 cores or more.
  priority: must
  stability: evolving
- id: ontic.platform.reads_never_stall
  statement: >-
    Every read Ontic makes of a path macOS can hold (Downloads for the
    archive import, the vault and every upload or artifact path /files,
    sources.read and an artifact source read, and the gate's symlink
    lookups along every path a call names) shall go through
    Ontic.Ops.Disk, which reads raw, past the VM's file server, in a task
    no caller is linked to, under a deadline of 5 s by default and 1 s for
    the gate's lookups. A read with no answer by then answers
    {:error, {:stalled, ms}} and logs one warning naming the path and where
    the read sits, while other File calls, page mounts and /healthz go on
    answering. Readers take turns: at most half the VM's dirty I/O threads
    read through Disk at once, stuck readers included, and a read past that
    waits for a turn until its deadline, then answers stalled without
    reading. The reader is left to finish, since a kill frees neither its
    system call nor its dirty I/O thread, and keeps its turn until it does;
    till then a Disk read in its folder or below it, or a walk over a tree
    that holds it, answers stalled at once, and while stuck reads hold every
    turn every Disk read does. A stalled symlink lookup during path resolution
    holds the folder containing the entry being checked, except that a lookup
    directly under the filesystem root holds only that entry. Reserve two
    turns for fast metadata and gate
    path resolution on the 10-thread host, leaving three turns for bulk reads
    and tree walks. On smaller schedulers both lanes share the existing
    total cap when it cannot fit both reservations. A walk returns up to
    5,000 files in name order and visits entries at most 12 levels below
    its root.
  priority: must
  stability: evolving
- id: ontic.platform.host_load
  priority: must
  stability: evolving
  statement: >-
    Ontic.Ops.HostLoad reads this machine's 1, 5 and 15 minute load averages
    every 10 seconds where background work runs, from /proc/loadavg on Linux
    with no subprocess and from sysctl on macOS under a one second deadline,
    and never in the test environment. current/0 answers from ETS with the
    loads, the online logical cores, their ratio and a band: calm under 2.0,
    warm under 3.0, hot from 3.0, and unknown when the load could not be read.
    The band is the one rule for how busy the CPU is, for the sidebar's gauge
    and the Machine section alike. It changes as far as two readings in a row
    agree, so a load near a limit does not flicker.
    A failed read leaves the process running. host_load_changed goes out on
    its topic only when the 1 minute load, to one decimal, or the band
    changes. A peer's snapshot carries host_load, which
    Ontic.Fleet.Remote.host_load/1 checks, with the band as its state, so both
    machines say the same. An older Ontic sends no state, and its band is worked
    out here from its figures. One that sends no load, or a 1 minute load or core count that is negative, not a number or
    past a sane bound, reads as nil, so no peer can break the rail.
- id: ontic.platform.load_news
  priority: must
  stability: evolving
  statement: >-
    The event stream of a linked machine tells the load at most every 30
    seconds, and only when it reads otherwise there than the last one that went
    out (OnticWeb.Peer.LoadNews): another band, a figure that comes or goes, the CPU's mean of a minute
    that moved by a tenth, the load by a fifth, or memory, swap or disk by a
    twentieth of its size. A new band goes out at once. Each load that goes out wakes every
    open page there, so one that says the same is left out. A page that shows
    the meters asks for readings of its own (ontic.platform.host_telemetry).
- id: ontic.platform.machine_capacity
  priority: must
  stability: evolving
  statement: >-
    Ontic.Ops.Capacity knows what this machine can do and has free, for
    choosing where work starts (ontic.decision.where_work_starts). It reads only
    while another machine is linked, by an entry in peers.json or a key, and
    never in the test environment. One machine alone starts no command for it
    and tests nothing. While linked it reads every 15 seconds the free share of
    all cores over the last minute, the free cores in units of a fast one, and
    the total, the available and the pressure of memory, and every minute the
    free space of the disk new worktrees land on. Fast and slow cores count
    apart where the system names them, and a slow one counts as what Linux says
    it can do, or as half a fast one on macOS, which does not say. On macOS the
    CPU counts come from Erlang's cpu_sup, which only
    Ontic.Ops.Capacity.CpuSup starts and asks; os_mon is carried and never
    started, so its own polling and alarms stay off. The speed of a core comes from one test
    of about a second in a process of its own, which waits until half the CPU is
    free and no agent runs a command. It is stored with a digest of the hardware
    and tested again only when the hardware or the test changes. No processor is
    known by name. Every reading has a time limit or reads a file the kernel
    makes, and one that fails is unknown alone. Unknown is nil, never zero and
    never full. current/0 answers from ETS, so no start, page or snapshot waits.
    cpu_before/0 answers the free share of all cores in the minute before the
    last one, so the two share no time. It stays on this machine.
    A snapshot carries the known values under capacity.
    Ontic.Fleet.Remote.capacity/1 checks each one; an older peer reads as
    unknown, and so does a value that makes no sense or a speed from another
    version of the test. Ontic.Fleet.Scheduler ranks machines by these values
    (ontic.workers.scheduler), and ontic.platform.host_load stays as it is.
- id: ontic.platform.host_telemetry
  priority: must
  stability: evolving
  statement: >-
    Ontic.Ops.HostTelemetry reads how full this machine is for the owner to
    look at: the busy share of all cores, memory with its parts, swap, the disk
    worktrees land on, and which agents work here with the CPU and memory of
    their processes. It reads every 5 seconds while a page shows it, else once
    in every 15 seconds for the history and the linked machines, when it asks no
    agent what it does (the line on the machine in a thread's workbench is no
    such page), and never by itself in the test environment. With no
    harness running it lists no processes. A viewer
    counts until it says it is gone, its page ends or it is silent for 75
    seconds. A linked machine that asks counts for 12 seconds, and a page that
    shows a linked machine has that one asked every 5 seconds.
    host_telemetry_changed goes out on its own topic only when a figure on the
    page would change, so the load's topic and the scheduler's readings
    (ontic.platform.machine_capacity) stay as they are. Linux answers from
    /proc and /sys with no command but df, macOS from sysctl, vm_stat and ps
    under a one second deadline. Unknown is nil and stands alone. An agent's
    processes are its harness (Ontic.Runtime.harness_processes/0), all below it
    and its process group, and only one in a turn or with work of its own
    running counts as working. A snapshot carries the figures under telemetry,
    never an agent. Those of a machine whose Ontic is too old
    (Ontic.Fleet.Protocol.too_old?/1) are not shown.
- id: ontic.platform.host_history
  priority: must
  stability: evolving
  statement: >-
    Ontic.Ops.HostTelemetry.history/0 answers the last 10 minutes of this
    machine as 40 columns of 15 seconds (Ontic.Ops.HostTelemetry.History), each
    with the reading and the load of its time, whether work waited for the CPU,
    the memory or the disk, and what each agent that worked took of the first two. It is kept whether or not a page
    shows it, in memory alone, so a restart empties it. A slot nobody read has
    no column, and one whose processes could not be read knows the total alone.
    The CPU of a column is the mean of its readings by the time each covers. An
    agent's name stands once, beside the columns, with its domain, so that a
    page or a link leaves out what it may not know.
    GET /peer/v1/operator/telemetry?since=SLOT sends a linked machine the
    columns from that slot on as history, all of them for a slot the clock here
    has not reached, and the names of the agents in them. An agent that the
    link's domains leave out is in nothing of it: no name, no id, no count, no
    sum and no mark. What it took is in the machine's totals alone. The side
    that asks holds the same wall over what it gets. It keeps the columns while a page there looks, and
    starts anew when the clock went back or the link's domains changed. Without
    since, as an older Ontic asks, no history is sent.
- id: ontic.platform.machine_weight
  priority: must
  stability: evolving
  statement: >-
    While a machine is linked, this machine's card on /instances has a Weight
    row with Automatic, Light, Standard and Beefy. With no linked
    machine the row is not there. A tap saves at once.
    Ontic.Ops.Capacity.Weight keeps the word in machine_weight in the config
    directory, and Automatic takes the file away. A weight takes the place of
    the measured speed of a core in the effective capacity, here and on the
    machines that read this one's snapshot. A machine with no free core still
    has nothing to give, whatever its weight. Each machine sets its own.
- id: ontic.platform.repo_catalog
  priority: must
  stability: evolving
  statement: >-
    Local repo discovery starts on request and publishes a single ETS snapshot.
    Reading the snapshot makes no database query and probes no files. Each
    scan reads the configured boards once, starts no subprocesses, and checks
    at most 500 entries per root. Checks run one at a time through Ontic.Ops.Disk
    and skip blocked paths. A stall ends that root's scan and leaves other
    roots available. Only primary Git checkouts are included. A direct metadata read for a
    registered board also supports linked worktrees. It reads the worktree's
    HEAD and follows gitdir and commondir to the shared config and refs.
    Each directory component must be a directory without following symlinks. Git config
    and packed branch refs are each bounded to 1 MiB. When discovery reads packed refs,
    every object ID, including a peeled tag, must have the same width of 40 or 64 hex digits.
    A malformed record anywhere in the file makes the read fail. Ontic reports
    malformed Git packed references and leaves branch presence unknown.
    The catalog records that error for the root, skips the affected checkout
    and continues indexing healthy siblings. If a later sibling stalls, recovery
    excludes rejected paths from the cached entries. Peer discovery reads the normalized host
    and full repository path from bounded Git config even after catalog eviction, without
    opening refs. The catalog keeps its short owner and repository names. Peer lookups and
    starts validate every directory component of the checkout, gitdir and commondir before
    reading config. The catalog and board lookup require a regular HEAD file in the
    checkout’s own Git directory. Primary checkouts and linked worktrees both require a regular file
    for any commondir pointer, even when its contents name the current directory.
    A repo can opt out in Git config, and its catalog identity contains no remote credentials. Before
    the first scan after a boot has finished, Catalog.ensure_loaded/1 starts
    one and waits for it up to its timeout, so a lookup that names a repo on
    disk right after a restart, such as an ad-hoc worker's start, finds it
    instead of answering that no such repo exists.
- id: ontic.platform.host_catalog
  priority: must
  stability: evolving
  statement: >-
    Ontic.HostCatalog keeps what this machine has for agents in one ETS
    snapshot that readers take without a call to its process: the active
    profiles from Ontic.Runtime.Profiles.list/1 and profileless?/0, the
    account of each (ontic.platform.profile_accounts), the shared skills under dotfiles' llms/skills, found beside the
    folder the Claude profile registry links to, with that folder's path
    (skills_root, kept when it can't be read), and the mcpd mounts in its
    released mounts.json with the disabled switch and the per-mount
    profile fences in its config.json, and the settings that delete
    transcripts (ontic.platform.transcripts_kept). On starter hosts with an explicit
    registry it checks enabled harness executables and profile resolution
    for doctor, lists no profile of a CLI that is not installed, and counts a
    harness whose profiles all have no login as not ready. It reads nothing else: no
    .claude.json, no mcpd token, and no write anywhere. A skill is a
    <name>/SKILL.md whose first 4 KiB open with frontmatter naming it; the
    scan skips dot folders, plugins, synced, root files and folders with no
    SKILL.md, and flags a symlinked skill whose target is gone as broken and
    one outside the checkout as a worktree copy. Each skill keeps the folder
    it resolves to (a broken link keeps its own path) and whether its
    frontmatter sets disable-model-invocation true, which /instances shows
    as Manual only. Nothing scans on a timer.
    A read of a snapshot older than 5 minutes asks for a scan in the
    background, Check now starts one unless one is running or one started
    in the last 5 s, and with :start_background the app scans once at boot.
    A scan runs in one task under Ontic.HostCatalog.Tasks, which holds one
    child, reads raw past the file server and never takes an Ontic.Ops.Disk
    turn. Each file gets 2,000 ms; a read past that marks the snapshot
    stalled with its path and keeps the last answer, and no other scan
    starts until the stuck read returns, while Ontic.Ops.Disk reads such as
    the gate's symlink lookups keep answering. In tests each async test
    owner reads its own snapshot.
- id: ontic.platform.transcripts_kept
  priority: must
  stability: evolving
  statement: >-
    A catalog scan tells which programs here are set to delete their own
    transcripts (Ontic.HostCatalog.Transcripts). For Claude Code it reads
    settings.json in .claude, in each .claude-* folder of the home that holds
    .claude.json, projects, sessions or settings.json, and in the home of each
    profile Ontic knows, each folder once and none of an archived profile. A
    file that is missing or cannot be read, and a cleanupPeriodDays that is not
    set or below 3650, is a finding. For Gemini CLI,
    which deletes by default, it is a settings.json in .gemini that cannot be
    read, comments aside, or does not set general.sessionRetention.enabled to
    false, and no settings.json once its tmp folder holds chats. Antigravity's
    data in .gemini alone is none. The findings stand on
    /instances with what is set and what to set (99999 days), and in the
    snapshot for linked machines. A link for one domain gets no profile of the
    other domain, and a folder that no profile names goes without its name. A
    machine on an older Ontic shows nothing. Only the values named here leave a
    settings.json. Ontic writes no setting, and a finding never raises a card, an
    alert or a wake and never changes /healthz, a session or a worker. A check
    that fails logs one line and finds nothing.
- id: ontic.platform.kept_on_disk
  priority: must
  stability: evolving
  statement: >-
    Settings shows what Ontic keeps on this machine's disk (Ontic.Ops.Kept): the
    size of the database, of the transcripts of its sessions with the date of
    the oldest, and of the backups folder with the time of the newest nightly
    one, and the free space. A row opens how many conversations and nights there
    are. A transcript shared by several sessions counts once and one that is gone
    not at all. A size that cannot be read is not known, never zero. A reading
    starts when somebody asks, runs in the background and holds for an hour, and
    a snapshot never waits for one. A linked machine shows its own in its sheet
    on Machines. Only a link for both domains gets them, since the sizes cover
    both, and a machine on an older Ontic shows none. Under Transcripts stands
    each program here that is set to delete them (ontic.platform.transcripts_kept).
    Ontic itself never shortens, rewrites or deletes a transcript, and Settings
    says so. Under Database it says what does go: the questions asked on a card
    and their answers, 30 days after they were asked, once it no longer waits.
- id: ontic.platform.profile_accounts
  priority: must
  stability: evolving
  statement: >-
    A catalog scan asks each profile's own CLI who is signed in (claude auth
    status --json, Codex's account/read, agy usage --json) and never reads a
    login file or sends a prompt. A signed-in answer holds for 30 minutes, or
    until the login file's time changes, and for 5 minutes for a Claude login
    with no such file. Check now asks all again, and a profile without a login
    is asked at every scan. The answer carries a key, a digest of the harness,
    the email and the organization's id, and none when the CLI does not report
    all of them, and says since when a profile has another account than before. The pickers, the Runs on grid and Settings name the account beside
    the profile, by its email and its organization. An organization that starts
    with the email, or reads Personal or Personal workspace beside one, is left
    out, also from what a linked machine sends; the key does not change. A profile whose CLI says it has no login reads "Not signed
    in" and cannot be picked. A CLI that fails, answers late or gets its login
    from the profile's own variables leaves the profile unknown and pickable,
    and no launch is refused over it. The account never shows in /healthz.
- id: ontic.platform.account_usage
  priority: must
  stability: evolving
  statement: >-
    Usage belongs to the account (ontic.decision.account_is_the_login).
    Ontic.Logins matches this machine's logins with those the linked
    machines' snapshots name, by the account's key alone, and gives each the
    newest reading of its account from any machine. A login with no key keeps
    its own numbers. From the moment a login file is newer than the CLI's last
    answer the login has no account and no numbers, and a scan starts at once
    whatever its age. A login this machine could not measure shows a linked
    machine's reading. Numbers read before a profile changed its account are
    dropped and measured again. The snapshot's logins carry the harness,
    profile, domain, account name, key, last known numbers and the owner's
    mark (ontic.domains.account_marks), under any domain focus, only of logins
    in a domain the reading machine's key serves, one with no domain only to a
    machine that serves both, and never a token or the words of a failed read.
    Building a snapshot measures nothing and asks for a catalog scan when the
    last one is over 5 minutes old.
- id: ontic.platform.repo_board_project
  priority: must
  stability: evolving
  statement: >-
    Worker and PM routing honors an explicit board project override. Otherwise
    the oldest project with the board's expanded workdir wins. An indexed
    exact match takes precedence over older unexpanded workdirs.
- id: ontic.platform.stalled_read_shown
  statement: >-
    A stalled read shall show as an error where its result would show,
    never as a hang: the Handover tab's Import row says Downloads could not
    be read and why in place of the file list, an archive import names the
    file it could not read, /files answers 503 with the file's name and
    why, an artifact source's backfill job and refresh fail with the path
    and why, and sources.read answers the agent the same words. The why for
    a stall reads "no answer within" the deadline and names macOS's folder
    guard and iCloud as the likely holders.
  priority: must
  stability: evolving
- id: ontic.platform.unreadable_folder_shown
  statement: >-
    A folder Ontic is refused or cannot find shall show as an error, never
    as an empty folder. Ontic.Ops.Disk.files/2 answers {:error, reason}
    when the root's stat or the root's listing fails (eacces, eperm,
    enoent, enotdir or any other reason), and leaves out a file or folder
    below the root that cannot be read, so one locked subfolder does not
    fail the location. Fetch.artifacts/2 then answers "Could not read
    <path>: <why>." for any such error, so an artifact source's backfill
    job and refresh fail with the path and why, and keeps "No .md, .txt
    or .vtt file at <path>." for a readable folder that holds none. For
    eacces and eperm the why reads "permission denied" and names macOS's
    Full Disk Access and Files and Folders settings as the likely cause.
  priority: must
  stability: evolving
- id: ontic.platform.refused_read_shown
  statement: >-
    A file Ontic is refused or cannot read shall show as an error with its
    path or name and why, never as a missing file or a source with nothing
    new. Only enoent reads as missing. For any other stat, realpath or read
    error (eacces, eperm, a stall or any other reason), Sources.read
    answers "Could not read <path>: <why>." in place of "No file at
    <path>.", /files answers "Could not read <name>: <why>." with 403 for
    eacces and eperm and 503 for any other reason in place of a 404, and an
    archive import refuses the file with the same words in place of "not a
    file on this Mac". Fetch.artifacts/2 of a location that is itself a
    file fails with that file's path and why when its read fails, while an
    unreadable file below a folder location is still left out.
    sources.refresh names each failed source and why in its message, one
    line each, ahead of what it added, and never says "Nothing new since
    the last look." while a source failed.
  priority: must
  stability: evolving
- id: ontic.platform.file_server_watchdog
  statement: >-
    Ontic.Ops.FileServerWatch shall time a File.stat of a file of the
    running release every 30 s. When one has no answer within 5 s it opens
    an episode: one error line with the file server's current stacktrace,
    as function names and arities, and the name and path of the request the
    file server is serving, never its other arguments, and /healthz's
    file_server field reads "degraded: " with how long and that request.
    No stat starts while one waits, so an episode logs once, and it ends
    when the stat answers, with the field back to "ok". The field never
    changes the status, and reads "not installed" where no watch runs, as
    in tests, which start their own.
  priority: must
  stability: evolving
- id: ontic.platform.versioned_settings
  statement: >-
    Workspace limits accept positive integers. A limit saved on the page wins over the config file, and the file wins over the default.
    Helpers default to 20 as advice and 200 at most, councils to 20 members, opened threads to 25,
    workers to 8, watches to 100 per target, and house runs to 500 per day (50 on starter). Idle and hang timers default to 60 and 20 minutes.
    Each peer queue defaults to 100 messages. Attachments and uploads have no size limit; a stored
    max_attachment_mb from before is ignored.
    Read helper_limit as helper_cap, including batch edits. Keep helper_limit on disk.
    Store other explicit limits in private.limits so release 7074a0bac can still edit
    settings after rollback. That release ignores these limits and preserves them
    for the next upgrade. Changed keyboard shortcuts lie there too, and any map of them is
    accepted, since the shell reads past a key it does not know. So do the switches of
    /settings/safety and how the owner set the machine up there (safety_preset, nil until then). Carry unknown stored keys through edits but reject new unknown inputs.
    A permanent approval commits the decision and any increase together.
    It preserves a higher limit and all unrelated settings.
    Settings shall validate typed workspace and project edits, serialize writes
    per scope and reject stale versions. Reject invalid scope keys before checking
    the version. Undo and restore append audited revisions. Undo names the change
    it reverses. Restoring version zero requires an existing revision.
    Sessions pin the current revisions at creation. The ledger listener refreshes
    committed settings before broadcasting. Explanations and diffs show the
    effective public keys and their sources. One-time presets default to Ask and
    sandboxing. Keep this setup preserves those defaults on starter hosts and
    retains Run free on legacy Home and Work hosts. Before opening a write
    transaction, screen raw strings and key-value pairs including nested profiles.
    Exclude private host and profile metadata from exports.
  priority: must
  stability: evolving
- id: ontic.platform.compatibility_fixtures
  statement: >-
    Scrubbed compatibility fixture builders under test/support
    (Ontic.CompatibilityFixtures) shall describe both existing production
    installations (Home serving work and personal with the home seed set
    and all four harnesses, and Work-only serving work with the work seed
    set in both named-profile and profileless modes) without reading host
    config files or production databases. Taking a compatibility snapshot
    shall exercise real production modules for instance config, effective
    launch argv (with credentials scrubbed), allowed child env key names
    (set and unset), domain and profile grants (including codex/team
    personal mapping and work-only defaults), board scope, Look version and
    presets, writing rule and house routing lines, usage window ordering,
    Run free and Ask gate/policy verdicts, bw-url and link kinds, peer
    compatibility, and wall-clock scheduling cadence. Snapshots shall carry
    zero raw credentials and fail with an exact diff on unexplained drift.
  priority: must
  stability: evolving
```

## Scenarios

```yaml spec-scenarios
- id: ontic.platform.scenario.public_snapshot
  covers:
    - ontic.platform.public_distribution
  given:
    - a release built from the public source
  when:
    - the maintainer times twenty installs
  then:
    - each install starts with neutral owner and profile settings
    - every trial recovers its confirmed decision from the project brief
- id: ontic.platform.scenario.paths_follow_config
  covers:
    - ontic.platform.paths_single_source
  given:
    - "the :ontic config sets the state root to /tmp/ontic-cfg-1/state"
  when:
    - Ontic.Paths resolves the archive root for project triage
  then:
    - it returns /tmp/ontic-cfg-1/state/archive/triage
- id: ontic.platform.scenario.no_home_literals_in_lib
  covers:
    - ontic.platform.paths_single_source
  given:
    - the production source under lib/
  when:
    - "an Ancora.SourceScan runs for System.user_home, a ~/ path literal and a /Users/ path literal, allowlisting lib/ontic/paths.ex"
  then:
    - the scan returns no matches
- id: ontic.platform.scenario.prod_layout
  covers:
    - ontic.platform.paths_prod_layout
  given:
    - the macOS production Paths config resolved for the home /Users/example
    - the projects triage and cedar
  when:
    - Ontic.Paths resolves every root
  then:
    - releases resolve to /Users/example/.local/lib/ontic/releases and the current link to /Users/example/.local/lib/ontic/current
    - backups resolve to /Users/example/.local/state/ontic/backups
    - the triage workdir resolves to /Users/example/.local/state/ontic/projects/triage and the cedar workdir to /Users/example/.local/state/ontic/projects/cedar
    - the triage archive and uploads roots contain the segment triage, and no cedar root equals a triage root
    - config resolves to /Users/example/.config/ontic and logs to /Users/example/Library/Logs/ontic
- id: ontic.platform.scenario.test_roots_per_run
  covers:
    - ontic.platform.test_roots_in_tmp
  given:
    - MIX_ENV=test and a test run whose OS pid is 48213
  when:
    - the application has booted under config/test.exs
  then:
    - every Ontic.Paths root starts with one directory under System.tmp_dir!() whose name contains 48213
    - no root starts with the OS user's real home directory
- id: ontic.platform.scenario.tripwire_mcpd_port
  covers:
    - ontic.platform.test_helper_tripwire
  given:
    - "the test config sets the mcpd URL to http://127.0.0.1:7425"
  when:
    - mix test starts
  then:
    - test_helper exits non-zero before any test runs
    - "the message names http://127.0.0.1:7425"
- id: ontic.platform.scenario.tripwire_localhost_port
  covers:
    - ontic.platform.test_helper_tripwire
  given:
    - "the test config sets the mcpd URL to http://localhost:7425/mcp"
  when:
    - mix test starts
  then:
    - test_helper exits non-zero before any test runs
- id: ontic.platform.scenario.tripwire_real_home
  covers:
    - ontic.platform.test_helper_tripwire
  given:
    - the OS user's home is /Users/example and HOME is set to /tmp/ontic-home-77
    - the test config sets the state root to /Users/example/.local/state/ontic
  when:
    - mix test starts
  then:
    - test_helper exits non-zero before any test runs
    - the message names /Users/example/.local/state/ontic
- id: ontic.platform.scenario.make_exports_tmp_home
  covers:
    - ontic.platform.make_redirects_home
  given:
    - the OS user's home is /Users/example
    - a :host test that records HOME, XDG_STATE_HOME and XDG_DATA_HOME
  when:
    - make gates-host runs it
  then:
    - each recorded value sits under the system tmp directory
    - no recorded value starts with /Users/example
    - the recipe removes the temporary home even if cache directories are read-only or unsearchable
    - cleanup preserves the contents and permissions of symlink targets outside the temporary home, including files and directories
    - successful cleanup preserves the runner's exit status when tests ran
- id: ontic.platform.scenario.unstubbed_request_raises
  covers:
    - ontic.platform.no_real_sockets
  given:
    - a CI-tier test with no Req.Test stub registered
  when:
    - "code calls Req.get with the app's Req options for http://example.com/healthz"
  then:
    - the call raises
    - no TCP connection to example.com is opened
- id: ontic.platform.scenario.test_children_absent
  covers:
    - ontic.platform.test_children_off
  given:
    - MIX_ENV=test
  when:
    - the application has started
  then:
    - the profiles watcher, the mcpd poller and the Recovery task are not running
    - Oban's config has no cron plugin and its testing mode is :manual
- id: ontic.platform.scenario.boundary_impl_from_config
  covers:
    - ontic.platform.boundaries_behind_behaviours
  given:
    - the bw boundary's implementation is set in config to a test module that records each call
  when:
    - Ontic files a bw ticket through the boundary
  then:
    - the recording module receives the call
    - no bw process starts
- id: ontic.platform.scenario.no_direct_tool_calls
  covers:
    - ontic.platform.boundaries_behind_behaviours
  given:
    - the production source under lib/
  when:
    - "an Ancora.SourceScan runs for System.cmd and erlexec spawns naming bw, secret-scan or agent-usage, and for the literal port 7425"
  then:
    - every match sits in the configured implementation module for that boundary
- id: ontic.platform.scenario.fakes_first_on_path
  covers:
    - ontic.platform.boundary_fakes_and_host_contracts
  given:
    - MIX_ENV=test
  when:
    - System.find_executable/1 resolves bw, secret-scan and agent-usage
  then:
    - each resolves to a file under test/support/bin
- id: ontic.platform.scenario.bw_host_contract
  covers:
    - ontic.platform.boundary_fakes_and_host_contracts
  given:
    - real bw on homebox, a temp git repo with no remote, and HOME and XDG_DATA_HOME in tmp
  when:
    - make gates-host runs the bw :host test
  then:
    - the test creates a ticket with real bw and asserts the JSON fields and exit codes the bw implementation parses
    - no board outside the temp repo changes
- id: ontic.platform.scenario.precommit_excludes_host_tiers
  covers:
    - ontic.platform.tier_tags
  given:
    - one test tagged :host, one tagged :concurrency, one tagged :e2e and one untagged
  when:
    - mix precommit runs
  then:
    - only the untagged test runs
- id: ontic.platform.scenario.host_and_e2e_select_tiers
  covers:
    - ontic.platform.tier_tags
  given:
    - one test tagged :host, one tagged :concurrency, one tagged :e2e, one Antigravity e2e test and one untagged
  when:
    - make gates-host runs, then make e2e runs
  then:
    - make gates-host runs exactly the :host and :concurrency tests
    - make e2e runs exactly the :e2e test, and the Antigravity e2e test does not run
- id: ontic.platform.scenario.gates_host_zero_tests
  covers:
    - ontic.platform.zero_tests_fail
  given:
    - no test carries the :host or :concurrency tag
  when:
    - "make gates-host runs and mix test prints \"0 tests, 0 failures\" and exits 0"
  then:
    - make gates-host exits non-zero and prints that zero host tests ran
- id: ontic.platform.scenario.e2e_zero_tests
  covers:
    - ontic.platform.zero_tests_fail
  given:
    - "the only e2e test is mistagged :ee2e"
  when:
    - make e2e runs
  then:
    - make e2e exits non-zero and prints that zero e2e tests ran
- id: ontic.platform.scenario.fixture_secret_fails_gates_host
  covers:
    - ontic.platform.gates_host_secret_scan
  given:
    - test/fixtures/claude/turn.jsonl holds a fake GitHub token shape, ghp_ followed by 36 letters
  when:
    - make gates-host runs
  then:
    - it exits non-zero and names test/fixtures/claude/turn.jsonl
- id: ontic.platform.scenario.uuidv7_keys_and_usec
  covers:
    - ontic.platform.schema_conventions
  given:
    - every Ecto schema under lib/ontic and the migrated ontic_test database
  when:
    - a schema walk reads each schema's primary key and timestamps, and information_schema is read for column defaults
  then:
    - each primary key is a UUIDv7 autogenerated in Elixir, and a freshly inserted row's id has version nibble 7
    - each timestamps field is utc_datetime_usec
    - no column outside Oban's tables and schema_migrations defaults to nextval
- id: ontic.platform.scenario.enum_check_constraint
  covers:
    - ontic.platform.schema_conventions
  given:
    - the pending_items table
  when:
    - "a raw insert sets kind to \"bogus\""
  then:
    - Postgres raises a check_violation and no row is written
- id: ontic.platform.scenario.list_by_inserted_at
  covers:
    - ontic.platform.list_ordering
  given:
    - "three pending items inserted at 09:00:00.000001, 09:00:00.000002 and 09:00:00.000003 whose ids sort in the reverse order"
  when:
    - the pending list is read
  then:
    - the items come back in inserted_at order
    - "the scan of lib/ rejects order_by on id unless the same query explicitly locks rows with FOR UPDATE or FOR SHARE"
- id: ontic.platform.scenario.project_rows_carry_project_id
  covers:
    - ontic.platform.project_id_on_rows
  given:
    - the project triage and a Triage PM session on it
  when:
    - the PM asserts a fact with one Slack source in triage, a disagreeing assert opens a conflict pending item, and the PM drafts a Slack reply that becomes a hold
  then:
    - the session, facts, sources, pending_items and holds rows carry triage's project_id
    - each change_rows entry recording those writes carries triage's project_id
- id: ontic.platform.scenario.one_local_instance
  covers:
    - ontic.platform.instances_local
  given:
    - a fresh database after priv/repo/seeds.exs
  when:
    - the instances table is read and Ontic.Instances is asked about the triage project
  then:
    - exactly one instances row exists, named as Ontic.Instances.name/0 answers, with self true and domains work and personal
    - triage's home_instance_id and the home_instance_id of every seeded node equal that row's id
    - Ontic.Instances answers local
- id: ontic.platform.scenario.lint_refuses_destructive
  covers:
    - ontic.platform.migration_lint_refuses
  given:
    - "a fixture migration whose change/0 runs alter table(:facts) with remove :value_text"
    - "a fixture migration whose change/0 runs rename table(:facts), :value_text, to: :text_value"
    - "a fixture migration whose change/0 runs alter table(:sources) with modify :kind, :integer, from: :string"
    - "a fixture migration whose change/0 runs alter table(:sources) with add :origin, :string, null: false"
  when:
    - mix ontic.lint.migrations runs over each fixture
  then:
    - each run exits non-zero
    - each output names the fixture file and the refused operation
- id: ontic.platform.scenario.lint_passes_additive
  covers:
    - ontic.platform.migration_lint_refuses
  given:
    - "a fixture migration whose up/0 creates table(:widgets) with add :name, :string, null: false, adds a nullable :note column to sources, and creates an index on facts(:project_id)"
    - its down/0 drops table(:widgets)
  when:
    - mix ontic.lint.migrations runs over it
  then:
    - it exits 0
- id: ontic.platform.scenario.delayed_drop_passes
  covers:
    - ontic.platform.migration_delayed_drop
  given:
    - "a fixture migration carrying @delayed_drop \"0.3.0\" whose change/0 removes facts.value_text"
  when:
    - mix ontic.lint.migrations runs over it
  then:
    - it exits 0
- id: ontic.platform.scenario.delayed_drop_needs_release
  covers:
    - ontic.platform.migration_delayed_drop
  given:
    - "a fixture migration carrying @delayed_drop \"\" whose change/0 removes facts.value_text"
  when:
    - mix ontic.lint.migrations runs over it
  then:
    - it exits non-zero and names the removal of value_text
- id: ontic.platform.scenario.precommit_fails_on_bad_migration
  covers:
    - ontic.platform.migration_lint_in_precommit
    - ontic.platform.test_hygiene_lint
  given:
    - a copy of the project whose priv/repo/migrations holds the remove :value_text fixture
  when:
    - mix precommit runs in that copy
  then:
    - precommit exits non-zero with the ontic.lint.migrations refusal in its output
- id: ontic.platform.scenario.held_read_leaves_vm_answering
  covers:
    - ontic.platform.reads_never_stall
    - ontic.platform.stalled_read_shown
  given:
    - "a vault folder holding poller.md and held.md, a FIFO no process writes, which never answers a read as a folder macOS holds never does"
  when:
    - Ontic.Files reads held.md for /files
  then:
    - while the read waits, File.read of another file, the Handover tab's mount and GET /healthz answer, /healthz with 200
    - "the read answers \"Could not read held.md: no answer within 5 s\" within its deadline plus a second, after one warning naming held.md"
    - Fetch.artifacts of the folder fails at once with the folder's path and the same why, and reads poller.md once held.md answers
- id: ontic.platform.scenario.held_downloads_shown
  covers:
    - ontic.platform.stalled_read_shown
  given:
    - a Disk read in Downloads stuck past its deadline
  when:
    - The owner opens the Handover tab
  then:
    - "the Import row shows \"Could not read Downloads: no answer within 5 s\" with why, and no empty-list line"
    - once the read answers, Check Downloads again lists the .jsonl files
- id: ontic.platform.scenario.file_server_jam_logged
  covers:
    - ontic.platform.file_server_watchdog
  given:
    - a process whose File.read of a FIFO no process writes holds the file server
  when:
    - the watch's File.stat has no answer within its threshold
  then:
    - "one error line names the file server's stack, :prim_file.read_file/1 first, and read_file of the FIFO's path"
    - "/healthz's file_server reads \"degraded: stuck for <n> s, serving read_file of <path>\" and no second error line follows while the stat waits"
    - once the FIFO is opened for writing, the stat answers and file_server reads ok
- id: ontic.platform.scenario.settings_race
  covers:
    - ontic.platform.versioned_settings
  given:
    - two tabs editing the same settings version
  when:
    - both save and a subsequent transaction rolls back
  then:
    - one edit wins, the other reports a stale version and rollback sends no notice
- id: ontic.platform.scenario.slow_transaction_names_opener
  covers:
    - ontic.platform.slow_transactions
  given:
    - a function whose last call opens a transaction that runs past the limit and holds a nested one
  when:
    - the transaction commits, rolls back or raises
  then:
    - one info line names that function and the time, and the caller gets the same result as before
- id: ontic.platform.scenario.compatibility_fixtures_catch_drift
  covers:
    - ontic.platform.compatibility_fixtures
  given:
    - scrubbed Home and Work-only compatibility fixtures built in isolated tmp directories with synthetic tokens
  when:
    - compatibility snapshots are captured and compared against baseline expectations or mutated by a simulated grant, env key, argv, or board drift
  then:
    - both Home and Work-only snapshots match their expected contracts and contain zero raw credentials
    - simulated drift produces a non-empty diff naming the exact changed path and old versus new values
```

## Verification

```yaml spec-verification
- kind: tagged_tests
  covers:
    - ontic.platform.public_distribution
    - ontic.platform.peer_recall
    - ontic.platform.peer_thread_open
    - ontic.platform.linux_host
    - ontic.platform.trusted_proxy
    - ontic.platform.watches_queue
    - ontic.platform.repo_catalog
    - ontic.platform.host_catalog
    - ontic.platform.transcripts_kept
    - ontic.platform.kept_on_disk
    - ontic.platform.profile_accounts
    - ontic.platform.account_usage
    - ontic.platform.repo_board_project
    - ontic.platform.bounded_commands
    - ontic.platform.stopped_commands_end
    - ontic.platform.paths_single_source
    - ontic.platform.worktree_databases
    - ontic.platform.slow_transactions
    - ontic.platform.after_commit
    - ontic.platform.portable_sql
    - ontic.platform.database_setting
    - ontic.platform.sqlite_write_gate
    - ontic.platform.sqlite_locks
    - ontic.platform.vm_locks
    - ontic.platform.sqlite_null_json
    - ontic.platform.sqlite_baseline
    - ontic.platform.sqlite_upgrade
    - ontic.platform.sqlite_triggers
    - ontic.platform.sqlite_search_tables
    - ontic.platform.sqlite_column_types
    - ontic.platform.sqlite_import
    - ontic.platform.sqlite_unique_jobs
    - ontic.platform.sqlite_snapshot
    - ontic.platform.finished_rows
    - ontic.platform.sqlite_restore
    - ontic.platform.sqlite_shrink
    - ontic.platform.starter_sqlite
    - ontic.platform.sqlite_writer_health
    - ontic.platform.quiet_boot
    - ontic.platform.reference_checks
    - ontic.platform.postgres_sql_counts
    - ontic.platform.paths_prod_layout
    - ontic.platform.test_roots_in_tmp
    - ontic.platform.test_helper_tripwire
    - ontic.platform.make_redirects_home
    - ontic.platform.no_real_sockets
    - ontic.platform.test_children_off
    - ontic.platform.boundaries_behind_behaviours
    - ontic.platform.boundary_fakes_and_host_contracts
    - ontic.platform.tier_tags
    - ontic.platform.zero_tests_fail
    - ontic.platform.gates_host_secret_scan
    - ontic.platform.schema_conventions
    - ontic.platform.list_ordering
    - ontic.platform.project_id_on_rows
    - ontic.platform.instances_local
    - ontic.platform.instance_config
    - ontic.platform.host_file
    - ontic.platform.host_files
    - ontic.platform.peer_links
    - ontic.platform.github_accounts
    - ontic.platform.sign_ins
    - ontic.platform.local_mcp_servers
    - ontic.platform.peer_registry
    - ontic.platform.temporary_machine
    - ontic.platform.copy_receipts
    - ontic.platform.copy_runs
    - ontic.platform.copy_transcripts
    - ontic.platform.copy_files_run
    - ontic.platform.copy_files
    - ontic.platform.copy_session_files
    - ontic.platform.copy_outside_conversations
    - ontic.platform.copy_check
    - ontic.platform.copy_preparing
    - ontic.platform.copy_antigravity_stores
    - ontic.platform.copy_teardown
    - ontic.platform.copy_commits
    - ontic.platform.copy_keep_status
    - ontic.platform.fleet_store
    - ontic.platform.peer_answers
    - ontic.platform.fleet_transport
    - ontic.platform.fleet_peer
    - ontic.platform.database_gone
    - ontic.platform.database_started_again
    - ontic.platform.restart_storm
    - ontic.platform.stop_in_seconds
    - ontic.platform.low_disk
    - ontic.platform.fleet_reason
    - ontic.platform.fleet_restarting
    - ontic.platform.open_line
    - ontic.platform.line_requests
    - ontic.platform.fact_sync
    - ontic.platform.fact_sync_match
    - ontic.platform.seed_sets
    - ontic.platform.enabled_harnesses
    - ontic.platform.migration_lint_refuses
    - ontic.platform.migration_lint_rebuild
    - ontic.platform.migration_delayed_drop
    - ontic.platform.migration_lint_in_precommit
    - ontic.platform.test_hygiene_lint
    - ontic.platform.reads_never_stall
    - ontic.platform.stalled_read_shown
    - ontic.platform.unreadable_folder_shown
    - ontic.platform.refused_read_shown
    - ontic.platform.file_server_watchdog
    - ontic.platform.host_load
    - ontic.platform.load_news
    - ontic.platform.machine_capacity
    - ontic.platform.host_telemetry
    - ontic.platform.host_history
    - ontic.platform.machine_weight
    - ontic.platform.compatibility_fixtures
    - ontic.platform.versioned_settings
```
