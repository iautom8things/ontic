# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

config :ontic,
  ecto_repos: [Ontic.Repo],
  generators: [timestamp_type: :utc_datetime_usec, binary_id: true]

# Repo defaults. Keys are UUIDv7 generated in Elixir (use Ontic, :schema), so
# migrations create uuid keys with no database default. Timestamps keep
# microseconds. Enums are text columns with a check constraint.
config :ontic, Ontic.Repo,
  migration_primary_key: [type: :binary_id],
  migration_foreign_key: [type: :binary_id],
  migration_timestamps: [type: :utc_datetime_usec]

# Oban OSS on the Basic engine. Cron jobs join plugins in the stages that add
# them; config/test.exs runs Oban with testing: :manual. The backfill queue
# runs at most 4 jobs at once, source chunks (priority 1) ahead of archive
# chunks (priority 2), so a small backfill never waits an hour behind
# another project's long archive; the watches queue runs 5 watch ticks
# (Ontic.Jobs.WatchTick), and the pr_watcher queue one PR poll per GitHub
# account at a time (Ontic.Jobs.PrWatchPoll, which schedules itself, so it
# needs no cron). Recovery requeues the backfill jobs a
# stopped node left executing at the next boot (Ontic.Backfill.Reconcile), so
# Lifeline is the backstop: it rescues a job left executing only after 90
# minutes, longer than an extractor turn may run
# (Ontic.Backfill.Extractor.turn_timeout/0, 60 minutes). A chunk of many
# turns can still outlast it, so a rescued attempt leaves a chunk that is
# still being read alone (ontic.backfill.interrupted_chunk_runs_once).
config :ontic, Oban,
  engine: Oban.Engines.Basic,
  repo: Ontic.Repo,
  queues: [
    default: 10,
    delivery: 8,
    orchestration: 4,
    fleet: 4,
    backfill: 4,
    evals: 2,
    watches: 5,
    pr_watcher: 2,
    sources_refresh: 1,
    house: 1
  ],
  lifeline: [rescue_after: {90, :minutes}],
  plugins: [
    Oban.Plugins.Pruner,
    {Oban.Plugins.Cron, crontab: [{"*/2 * * * *", Ontic.Jobs.ReliabilitySweep}]}
  ]

# The GitHub account that reads each domain's repos for the PR watcher
# (Ontic.PrWatcher), through `gh auth token --user <account>`. A domain with
# no account gets no PR watch.
config :ontic, :github_accounts, %{}
config :ontic, :hidden_skills, []

# Children that reach outside systems (the profiles watcher, the mcpd poller,
# Recovery) start only when this is true. config/test.exs turns it off.
config :ontic, :start_background, true

# Linked machines keep the facts of a shared project the same.
config :ontic, Ontic.Fleet.FactSync, on: true

# What keeps terminals, the first one that is there (Ontic.Terminals).
config :ontic, Ontic.Terminals,
  backends: [{"rex", Ontic.Terminals.Backend.Rex}, {"tmux", Ontic.Terminals.Backend.Tmux}]

# Temporary machines rest (ontic.decision.temporary_machine_copies). Off, no page shows them and
# nothing is copied or checked (Ontic.Instances.temporary_machines?/0).
config :ontic, :temporary_machines, false

# What a temporary machine has copied to the one that keeps its copies.
config :ontic, Ontic.Fleet.Copies,
  kinds: [
    Ontic.Fleet.Copies.ThreadRecord,
    Ontic.Fleet.Copies.SessionRecord,
    Ontic.Fleet.Copies.TurnUse,
    Ontic.Fleet.Copies.HoldRecord,
    Ontic.Fleet.Copies.ArtifactRecord,
    Ontic.Fleet.Copies.CheckpointRecord,
    Ontic.Fleet.Copies.WorkerRecord,
    Ontic.Fleet.Copies.SwarmRecord,
    Ontic.Fleet.Copies.SwarmPostRecord,
    Ontic.Fleet.Copies.FactRecord
  ]

# Claude sessions run in Code Mode: the model batches tool calls into one
# script, so a chat takes fewer round trips and keeps outputs out of its
# context (Ontic.Runtime.Launch). False turns it off.
config :ontic, :claude_code_mode, true

# Options every Req request starts from. config/test.exs routes them to
# Req.Test, so an unstubbed request raises instead of opening a socket.
config :ontic, :req_options, []

# A stop waits this long for each server's open connections. A linked machine's
# connection never ends by itself, and the default is 15 seconds.
config :ontic, OnticWeb.AgentEndpoint, http: [thousand_island_options: [shutdown_timeout: 2_000]]

# Configure the endpoint
config :ontic, OnticWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  http: [thousand_island_options: [shutdown_timeout: 2_000]],
  render_errors: [
    formats: [html: OnticWeb.ErrorHTML, json: OnticWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Ontic.PubSub,
  live_view: [signing_salt: "pvBAsMyU"]

# The setup pages for a linked machine. It opens no port (OnticWeb.PageEndpoint). Its salt is its
# own, so what a setup page signs counts for no other endpoint.
config :ontic, OnticWeb.PageEndpoint,
  adapter: Bandit.PhoenixAdapter,
  server: false,
  render_errors: [formats: [html: OnticWeb.ErrorHTML], layout: false],
  pubsub_server: Ontic.PubSub,
  live_view: [signing_salt: "t7KfWq2Z"]

# Configure the mailer
#
# By default it uses the "Local" adapter which stores the emails
# locally. You can see the emails in your browser, at "/dev/mailbox".
#
# For production it's recommended to configure a different adapter
# at the `config/runtime.exs`.
config :ontic, Ontic.Mailer, adapter: Swoosh.Adapters.Local

# The services an agent can subscribe to, each with its adapter (ontic.events).
config :ontic, Ontic.Events,
  providers: %{
    "jira" => Ontic.Events.Jira,
    "sentry" => Ontic.Events.Sentry,
    "slack" => Ontic.Events.Slack
  }

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.25.4",
  ontic: [
    args:
      ~w(js/app.js js/boot.js js/terminal.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: "assets",
    env: %{
      "NODE_PATH" => [
        "../deps",
        Path.relative_to(Mix.Project.build_path(), Path.expand("../assets", __DIR__), force: true)
      ]
    }
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.1.12",
  ontic: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: "."
  ]

# Configure Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Use Jason for JSON parsing in Phoenix and keep setup claim codes out of logs
config :phoenix, :json_library, Jason
config :phoenix, :filter_parameters, ["password", "token", "code", "answers"]

# The database this build is for (ONTIC_DB, read in mix.exs).
config :ontic, :db, Ontic.MixProject.db()

# SQLite takes one writer at a time, so its pool queues them. Oban does not know
# Ontic's engine for a SQLite one, and would pick Postgres's prefix, notifier
# and peer.
if Ontic.MixProject.db() == :sqlite do
  # Erlang's allocator and SQLite's own memory count each take one lock for all
  # connections, so with both, queries get slower the more of them run at once.
  # The count can only be left out when SQLite is compiled.
  config :exqlite,
    disable_erlang_allocator: true,
    force_build: true,
    make_env: %{"EXQLITE_SYSTEM_CFLAGS" => "-DSQLITE_DEFAULT_MEMSTATUS=0"}

  config :ontic, Ontic.Repo,
    pool: Ontic.Repo.Pool,
    busy_timeout: 5_000,
    priv: "priv/sqlite"

  config :ontic, Oban,
    engine: Ontic.Oban.LiteEngine,
    prefix: false,
    notifier: Oban.Notifiers.PG,
    peer: Oban.Peers.Isolated
end

# A Postgres build has the adapter in its tests only.
if Ontic.MixProject.db() == :sqlite or config_env() == :test do
  config :ecto_sqlite3, json_library: Ontic.Repo.SqliteJson
end

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
