import Config

lane = System.get_env("ONTIC_LANE")

if lane do
  reserved =
    ~w(prod production dev development test default main master live control stage staging system postgres template0 template1)

  unless Regex.match?(~r/\A[a-z][a-z0-9_]{1,31}\z/, lane) and lane not in reserved and
           not String.starts_with?(lane, "ontic_") do
    raise "invalid ONTIC_LANE"
  end

  if Enum.any?(
       ~w(ONTIC_DEV_DATABASE ONTIC_TEST_DATABASE DATABASE_URL PGDATABASE PGSERVICE PGHOSTADDR),
       &System.get_env/1
     ),
     do: raise("database overrides conflict with ONTIC_LANE")
end

partition = System.get_env("MIX_TEST_PARTITION", "1")

if lane && partition not in ~w(1 2 3 4), do: raise("invalid lane partition")

pool = if lane, do: 8, else: System.schedulers_online() * 2

# One bcrypt round in test, so a sign-in costs microseconds, not 250 ms.
config :bcrypt_elixir, :log_rounds, 1

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
# Under concurrent host load, shared SQL sandbox connections need more time
# for checkout and a wider CoDel queue window to avoid dropping requests.
config :ontic, Ontic.Repo,
  database:
    if(lane,
      do: "ontic_test_#{lane}_#{partition}",
      else: "ontic_test#{System.get_env("MIX_TEST_PARTITION")}"
    ),
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: String.to_integer(System.get_env("ONTIC_TEST_POOL_SIZE", to_string(pool))),
  timeout: 60_000,
  queue_target: 5_000,
  queue_interval: 10_000

# Cmd K's message search waits for no pause in the typing here.
config :ontic, :message_search_pause_ms, 0

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :ontic, OnticWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: String.duplicate("ontic-test-key-base-not-a-secret", 2),
  server: false

# In test we don't send emails
config :ontic, Ontic.Mailer, adapter: Swoosh.Adapters.Test

# Every root sits in one tmp dir per test run, named with the OS pid, so two
# runs never share a root and none touches the real home.
# Keep scratch files outside the protected /tmp/ontic-* Fleet socket prefix.
test_root = Path.join(System.tmp_dir!(), "test-ontic-#{System.pid()}")

config :ontic, Ontic.Runtime.SessionTmp, root: System.tmp_dir!()

config :ontic, Ontic.Paths,
  lib: Path.join(test_root, "lib"),
  state: Path.join(test_root, "state"),
  config: Path.join(test_root, "config"),
  logs: Path.join(test_root, "logs"),
  downloads: Path.join(test_root, "downloads"),
  vault: Path.join(test_root, "vault")

config :ontic, Ontic.ExternalSessions, home: Path.join(test_root, "home")

# No test waits for a scan of the repos, which finds none here.
config :ontic, OnticWeb.LinkedRepos, scan_ms: 0

# Archive imports freeze through the recording impl, which sets no flag, so
# the tmp root stays removable and Linux CI needs no chflags (04b T18).
config :ontic, Ontic.Archive.Freeze, Ontic.Archive.Freeze.Recording

# Non-secrets tests never fork secret-scan; explicit CLI / host tests opt into
# Ontic.Secrets.CLI via Ontic.TestEnv.put/2.
config :ontic, Ontic.Secrets, impl: Ontic.Secrets.Clean

# Non-Beadwork tests never fork bw or bw-url; explicit Beadwork tests opt into
# an in-memory fake or Ontic.Bw.CLI via Ontic.TestEnv.put/2.
config :ontic, Ontic.Bw, impl: Ontic.Bw.Forbidden

# Ontic.Usage finds no agent-usage in tests, so a page that reads limits
# never runs the host's own; a test that needs rows puts test/support/bin
# on the PATH it gives through Ontic.TestEnv.put/2.
config :ontic, Ontic.Usage, env: [{"PATH", ""}]

# Worktree commands see the system's git and no wt from the shell that runs
# the tests; a test that wants one puts its own PATH here.
config :ontic, Ontic.Worktrees, env: [{"PATH", "/usr/bin:/bin"}]

# A project's Worktrees tab reads each worktree's status from an in-memory
# stub, so no test forks git status; a test sets answers with
# Ontic.TestEnv.put/2 (ontic.worktrees.status).
config :ontic, Ontic.Worktrees.Status, impl: Ontic.Worktrees.Status.Stub

# The thread's diff drawer reads git through an in-memory stub, so no test
# forks git outside the diff's boundary test (ontic.git_diff.git_safety).
config :ontic, Ontic.Worktrees.Diff, impl: Ontic.Worktrees.Diff.Stub

# No test starts a command; a test says what the system answers with
# Ontic.TestEnv.put/2, and only the :host tests use the real module
# (ontic.command_routines.req.runner).
config :ontic, Ontic.CommandRoutines, exec: Ontic.CommandRoutines.Exec.Stub

# Tests run as a Home host with a seeded project, which the public defaults
# do not name (Ontic.Instances.Config.host/0).
config :ontic, :host_defaults, Ontic.TestHostDefaults

# No queues, plugins or cron in test; tests drain jobs by hand.
config :ontic, Oban, testing: :manual

# Ontic's own model queues nothing on its own in tests and never runs a
# harness; its tests turn it on and stub the runner with Ontic.TestEnv.put/2
# (ontic.house.req.jobs).
config :ontic, Ontic.House, enabled: false, runner: Ontic.House.Forbidden
config :ontic, Ontic.Evals.Judge, runner: Ontic.House.Forbidden
config :ontic, Ontic.Cards.Asks, runner: Ontic.House.Forbidden

# Sessions pass each text delta through as it comes; the pace's own tests
# turn it on per session (ontic.runtime.session.req.paced_text).
config :ontic, Ontic.Runtime.Session, pace: false

config :ontic, Ontic.Mcpd, helper: nil

# No test asks mcpd for services; a test of events puts its own source in place.
config :ontic, Ontic.Events, providers: %{}

# Every profile counts as installed, so tests need no registry on disk; the
# host check's own tests turn it on (ontic.domains.req.default_runtime).
config :ontic, Ontic.Runtime.Profiles, check_installed: false

# A test never asks this machine's own CLIs who is signed in.
config :ontic, Ontic.HostCatalog.Accounts, ask: false

# Nor does a scan read this machine's own settings.
config :ontic, Ontic.HostCatalog.Transcripts, home: Path.join(test_root, "home")

# The profiles watcher, the mcpd poller and Recovery stay off.
config :ontic, :start_background, false

# The fact sync's own tests turn it on.
config :ontic, Ontic.Fleet.FactSync, on: false

# The PR watcher reads a stub token and runs no gh command; both domains
# have an account, and a test drops one with Ontic.TestEnv.put/2.
config :ontic, Ontic.PrWatcher, token: Ontic.PrTokenStub
# No test signs in to anything. One that needs a sign-in brings a made-up program.
config :ontic, Ontic.SignIns, commands: %{}
config :ontic, :github_accounts, %{work: "work-account", personal: "personal-account"}

# Every Req request goes to Req.Test; one with no stub raises.
config :ontic, :req_options, plug: {Req.Test, Ontic.Req}

# No test reads Exoterm with the token of the shell that runs it.
config :ontic, Ontic.Artifacts.Exoterm, token: nil

# No page a test opens starts a browser for its tiles; a test about them turns
# this on and puts a stub under :part_snap (ontic.artifacts.thumbs).
config :ontic, Ontic.Artifacts.Thumbs, enabled: false

# Disable swoosh api client as it is only required for production adapters
config :swoosh, :api_client, false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

# A commit inside the sandbox sends no change notice, since the shared
# listener cannot read a sandboxed row. A test that wants them names a target
# with Ontic.TestEnv.put/2 (Ontic.Repo.after_commit/1).
config :ontic, :change_listener, false

# Every session saves the same house texts, and a test's transaction stays open until it ends, so
# tests would wait on each other. A test about saved layers turns it on with Ontic.TestEnv.put/2.
config :ontic, :save_sent_layers, false

# A SQLite build's tests each get a file of their own there (Ontic.TestPool).
if Ontic.MixProject.db() == :sqlite do
  config :ontic, Ontic.Repo,
    database: Path.join(test_root, "sqlite/ontic.db"),
    pool: Ontic.TestPool,
    pool_size: 1
end
