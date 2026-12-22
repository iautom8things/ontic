Here is the platform spec, verbatim.

````markdown
# Platform conventions and test isolation

The rules every Ontic stage builds on: where host files live, how tests stay
away from Owner's real home and live services, which test tier runs what, and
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

CI has no harnesses, warden, bw or mcpd, so the host and e2e tiers run on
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

Modules: Ontic.Paths, Ontic.Instances, Mix.Tasks.Ontic.Lint.Migrations,
Ontic.Ops.Disk, Ontic.Ops.FileServerWatch.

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
  - lib/ontic/paths.ex
  - lib/ontic/instances.ex
  - lib/mix/tasks/ontic.lint.migrations.ex
  - lib/ontic/ops/disk.ex
  - lib/ontic/ops/file_server_watch.ex
  - test/test_helper.exs
  - Makefile
  - config/test.exs
decisions:
  - ontic.decision.postgres
  - ontic.decision.test_tiers
  - ontic.decision.spec_gate
  - ontic.decision.raw_transcripts
```

## Requirements

```yaml spec-requirements
- id: ontic.platform.paths_single_source
  statement: >-
    Ontic.Paths shall be the only source of host roots. Releases, the current
    release link, state, archive, uploads, project workdirs, backups, config
    and logs each come from the :ontic application config (the lib, state,
    config and logs keys under Ontic.Paths) through Ontic.Paths.roots/0 and
    its accessors releases_dir/0, current_link/0, state_dir/0, backups_dir/0,
    config_dir/0, logs_dir/0, archive_dir/1, uploads_dir/1 and workdir/1.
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
- id: ontic.platform.paths_prod_layout
  statement: >-
    With the production config, Ontic.Paths shall resolve releases and the
    current link under ~/.local/lib/ontic, the archive, uploads, project
    workdirs and backups under ~/.local/state/ontic, keys and passwords under
    ~/.config/ontic, and logs under ~/Library/Logs/ontic. Each root tied to a
    project (archive, uploads, workdir) includes the project's slug as a path
    segment, so two projects never share a directory.
  priority: must
  stability: evolving
- id: ontic.platform.test_roots_in_tmp
  statement: >-
    In the test env, every root Ontic.Paths returns shall sit inside one
    directory under System.tmp_dir!/0 whose name carries the OS pid of the
    test run, so two concurrent runs never share a root and no root sits under
    the real home.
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
    a path built from the environment lands in tmp rather than in Owner's
    home. Only ASDF_DATA_DIR and MIX_HOME keep their real values, so the
    toolchain still loads.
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
    make gates-host shall run secret-scan scan over test/fixtures and fail
    when it reports any finding.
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
    Every query that returns a list shall order by inserted_at or a seq
    column. No query in lib/ orders by id.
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
    In week one the instances table shall hold exactly one row, homebox, with
    self true and the domains work and personal. Every project and node
    carries a home_instance_id naming that row, and Ontic.Instances answers
    local for every project (locality/1 and local?/1). Ontic.Instances.local!/0
    writes the row on a fresh database.
  priority: must
  stability: evolving
- id: ontic.platform.migration_lint_refuses
  statement: >-
    ontic.lint.migrations shall exit non-zero, naming the migration file, its
    line and the operation, when a migration's change/0 or up/0, or a
    function of the module they call, drops a table, removes a column,
    renames a table or column (written inline or bound to a variable),
    changes a column's type, modifies a column without from: naming its old
    type, makes a column NOT NULL without a default (through add on an
    existing table or through modify; default: nil is no default), or runs
    SQL through execute, as a string or a ~s or ~S sigil, that drops a table
    or column, renames, changes a type, sets NOT NULL or adds a NOT NULL
    column without a default. It exits 0 for migrations that only create
    tables, add nullable or defaulted columns, widen a column (one already
    NOT NULL included) or add indexes, and it ignores down/0 and the
    functions only down/0 calls.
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
    turn every Disk read does.
  priority: must
  stability: evolving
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
```

## Scenarios

```yaml spec-scenarios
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
    - the production Paths config resolved for the home /Users/example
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
    - "an Ancora.SourceScan of lib/ finds no order_by on id"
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
    - exactly one instances row exists, named homebox, with self true and domains work and personal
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
    - Owner opens the Handover tab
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
```

## Verification

```yaml spec-verification
- kind: tagged_tests
  covers:
    - ontic.platform.paths_single_source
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
    - ontic.platform.migration_lint_refuses
    - ontic.platform.migration_delayed_drop
    - ontic.platform.migration_lint_in_precommit
    - ontic.platform.reads_never_stall
    - ontic.platform.stalled_read_shown
    - ontic.platform.unreadable_folder_shown
    - ontic.platform.refused_read_shown
    - ontic.platform.file_server_watchdog
```
````

That is the whole file.
