import Config

# config/runtime.exs runs in every env, at boot in the release and after
# compilation under Mix. Nothing here is compile-time config.

# A linked git worktree gets its own databases and ports. Its .git is a file that
# names a folder on this machine, which is false in the main checkout, CI, a
# container and a release. It stays out of dev.exs and test.exs, where a value
# that differs per folder would recompile everything.
worktree =
  with true <- config_env() in [:dev, :test],
       {:ok, "gitdir: " <> dir = link} <- File.read(".git"),
       true <- dir =~ "/worktrees/" and File.dir?(String.trim(dir)) do
    <<n::28, _::bitstring>> = :erlang.md5(link)
    %{db: "_wt" <> String.pad_leading("#{n}", 9, "0"), port: 20_000 + 2 * rem(n, 5_000)}
  else
    _ -> %{db: "", port: 4000}
  end

sqlite? = Application.get_env(:ontic, :db) == :sqlite

# The release's LaunchAgent sets PHX_SERVER, so both endpoints serve.
if config_env() != :test && System.get_env("PHX_SERVER") do
  config :ontic, OnticWeb.Endpoint, server: true
  config :ontic, OnticWeb.AgentEndpoint, server: true
end

# The agent endpoint serves /healthz and /ops/* on loopback, and nothing
# proxies it (ontic.decision.split_endpoints). The release takes AGENT_PORT
# from its LaunchAgent, which bin/ontic-ship fills in from the instance file.
# Dev keeps it off 4849, where the release listens.
agent_port =
  case config_env() do
    :prod -> String.to_integer(System.get_env("AGENT_PORT", "4849"))
    :dev -> String.to_integer(System.get_env("AGENT_PORT", "#{worktree.port + 1}"))
    :test -> 4003
  end

config :ontic, OnticWeb.AgentEndpoint,
  url: [host: "127.0.0.1", port: agent_port],
  adapter: Bandit.PhoenixAdapter,
  http: [ip: {127, 0, 0, 1}, port: agent_port],
  render_errors: [formats: [json: OnticWeb.ErrorJSON], layout: false]

if config_env() == :dev do
  cond do
    db = System.get_env("ONTIC_DEV_DATABASE") -> config :ontic, Ontic.Repo, database: db
    sqlite? -> config :ontic, Ontic.Repo, database: Path.expand("../tmp/ontic_dev.db", __DIR__)
    System.get_env("ONTIC_LANE") -> :ok
    true -> config :ontic, Ontic.Repo, database: "ontic_dev#{worktree.db}"
  end

  config :ontic, OnticWeb.Endpoint,
    http: [port: String.to_integer(System.get_env("PORT", "#{worktree.port}"))]
end

# Every root sits in one tmp dir per test run, named with the OS pid, so two
# runs never share a root and none touches the real home.
# Keep scratch files outside the protected /tmp/ontic-* Fleet socket prefix.
if config_env() == :test do
  test_root = Path.join(System.tmp_dir!(), "test-ontic-#{System.pid()}")

  config :ontic, Ontic.Paths,
    lib: Path.join(test_root, "lib"),
    state: Path.join(test_root, "state"),
    config: Path.join(test_root, "config"),
    logs: Path.join(test_root, "logs"),
    downloads: Path.join(test_root, "downloads"),
    vault: Path.join(test_root, "vault")

  # A session that a test never ends leaves its folder, and Plug the one of each upload.
  config :ontic, Ontic.Runtime.SessionTmp, root: test_root
  System.put_env("PLUG_TMPDIR", test_root)

  config :ontic, Ontic.ExternalSessions, home: Path.join(test_root, "home")

  # Nor does a scan read this machine's own settings.
  config :ontic, Ontic.HostCatalog.Transcripts, home: Path.join(test_root, "home")

  if sqlite?, do: config(:ontic, Ontic.Repo, database: Path.join(test_root, "sqlite/ontic.db"))
end

if config_env() == :test and worktree.db != "" and !System.get_env("ONTIC_LANE") and !sqlite? do
  config :ontic, Ontic.Repo,
    database: "ontic_test#{worktree.db}#{System.get_env("MIX_TEST_PARTITION")}"
end

if config_env() == :dev do
  home = Ontic.Paths.home()

  if Ontic.Compat.HostDefaults.default_seed_set() == :starter do
    root = System.get_env("ONTIC_LANE_ROOT", Path.expand("../tmp/dev", __DIR__))
    file = Path.join(root, "config/instance")

    if File.exists?(file) do
      instance = Ontic.Instances.Config.read_instance!(home, file)
      config :ontic, Ontic.Instances.Config, Map.to_list(instance)
    end

    config :ontic, :setup_mode, :public_dev
    config :ontic, Ontic.Bw.Distribution, bundle_dir: Path.join(root, "beadwork")
  end

  defaults = Ontic.Compat.HostDefaults.repos(home)

  roots =
    case System.get_env("ONTIC_REPOS_ROOTS") do
      nil -> defaults[:roots]
      paths -> String.split(paths, ":", trim: true)
    end

  config :ontic, Ontic.Repos, Keyword.replace!(defaults, :roots, roots)

  dev_github =
    if Ontic.Compat.HostDefaults.default_seed_set() == :starter do
      %{
        personal: System.get_env("ONTIC_GITHUB_PERSONAL_ACCOUNT"),
        work: System.get_env("ONTIC_GITHUB_WORK_ACCOUNT")
      }
    else
      %{
        personal:
          System.get_env("ONTIC_GITHUB_PERSONAL_ACCOUNT") ||
            Ontic.Compat.HostDefaults.github_account(),
        work:
          System.get_env("ONTIC_GITHUB_WORK_ACCOUNT") ||
            Ontic.Compat.HostDefaults.github_account()
      }
    end
    |> Map.reject(fn {_k, v} -> v in [nil, ""] end)

  config :ontic, :github_accounts, dev_github
end

if config_env() == :prod do
  home = System.get_env("HOME") || System.user_home!()
  linux? = :os.type() == {:unix, :linux}

  roots =
    if linux? do
      paths = Ontic.Paths.linux(home, System.get_env())
      config :ontic, Ontic.Paths, paths
      config :ontic, :service_path, Ontic.Paths.service_path(home, System.get_env())
      paths
    else
      [config: Path.join(home, ".config/ontic"), state: Path.join(home, ".local/state/ontic")]
    end

  config_dir = roots[:config]

  # This host's own values (ontic.platform.host_file). HostDefaults answers from
  # them in the rest of this file too, so they are set here and not only at the end.
  {host_file, host_file_problem} =
    Ontic.Compat.HostFile.read(
      Path.join(config_dir, "host.json"),
      Path.join(roots[:state], "host.json.good")
    )

  Application.put_env(:ontic, :host_file, host_file)
  config :ontic, host_file: host_file, host_file_problem: host_file_problem

  # What this host is: its name, domains, seed set, harnesses and ports, from
  # the instance file beside the secrets and the fleet alias. A missing or
  # wrong instance file stops the boot with a message that names it
  # (ontic.platform.instance_config).
  instance = Ontic.Instances.Config.read_instance!(home, Path.join(config_dir, "instance"))
  config :ontic, Ontic.Identity, Ontic.Identity.read!(config_dir)
  config :ontic, Ontic.Instances.Config, Map.to_list(instance)

  starter? = instance.seed_set == :starter

  starter_path = fn name ->
    case starter? && System.get_env(name) do
      value when value in [false, nil, ""] -> nil
      "/" <> _ = path -> path
      _ -> raise "#{name} requires an absolute path"
    end
  end

  profiles_root = starter_path.("ONTIC_PROFILES_ROOT")
  shim_dir = starter_path.("ONTIC_SHIM_DIR")

  shim_names = [claude: "claude", codex: "codex", antigravity: "agy"]

  if starter? do
    # Starter installs keep hidden skills and private GitHub account defaults
    # empty and never scan private repo roots or classify employer GitHub orgs
    # by default.
    config :ontic, :hidden_skills, []
    config :ontic, Ontic.Paths, vault: Path.join(roots[:state], "vault")
    config :ontic, Ontic.Secrets, impl: Ontic.Secrets.Builtin

    if profiles_root do
      config :ontic, Ontic.Runtime.Profiles, root: profiles_root
    end

    if shim_dir do
      config :ontic, Ontic.Runtime.Launch, shim_dir: shim_dir
    end

    names = [claude: "CLAUDE", codex: "CODEX", antigravity: "AGY", grok: "GROK"]

    binary_path = fn name ->
      case System.get_env("ONTIC_#{name}_BIN") do
        "" -> nil
        path -> path
      end
    end

    pins =
      for {h, name} <- names,
          keys = if(h == :antigravity, do: ["ANTIGRAVITY", name], else: [name]),
          pin = Enum.find_value(keys, binary_path),
          do: {h, pin}

    config :ontic, Ontic.Ops.Health,
      look_cache: :auto,
      secret_scan: :builtin,
      protocol_canary: nil,
      acceptance_running: :auto,
      shims:
        for(
          {harness, name} <- shim_names,
          shim_dir != nil,
          not Keyword.has_key?(pins, harness),
          do: Path.join(shim_dir, name)
        )

    # With no registry, keep native verification and treat the shims as executable pins.
    pins =
      if shim_dir && is_nil(profiles_root) do
        defaults = for {h, name} <- shim_names, do: {h, Path.join(shim_dir, name)}
        Keyword.merge(defaults, pins)
      else
        pins
      end

    config :ontic, Ontic.Runtime.Executables, pins

    starter_github =
      %{
        personal: System.get_env("ONTIC_GITHUB_PERSONAL_ACCOUNT"),
        work: System.get_env("ONTIC_GITHUB_WORK_ACCOUNT")
      }
      |> Map.reject(fn {_k, v} -> v in [nil, ""] end)

    config :ontic, :github_accounts, starter_github
  else
    # The account the owner saved in Settings wins over these (Ontic.GithubAccounts).
    [work_github, personal_github] =
      for name <- ~w(WORK PERSONAL) do
        case System.get_env("ONTIC_GITHUB_#{name}_ACCOUNT") do
          value when value in [nil, ""] -> Ontic.Compat.HostDefaults.github_account()
          value -> value
        end
      end

    github_accounts =
      %{}
      |> then(fn acc ->
        if :personal in instance.domains, do: Map.put(acc, :personal, personal_github), else: acc
      end)
      |> then(fn acc ->
        if :work in instance.domains, do: Map.put(acc, :work, work_github), else: acc
      end)
      |> Map.reject(fn {_k, v} -> v in [nil, ""] end)

    config :ontic, :github_accounts, github_accounts
  end

  # Which folders hold repos, and which of them are work. Both are empty without
  # a host.json, on every kind of install.
  repos = Ontic.Compat.HostDefaults.repos(home)

  repo_roots =
    case System.get_env("ONTIC_REPOS_ROOTS") do
      nil -> repos[:roots]
      paths -> String.split(paths, ":", trim: true)
    end

  config :ontic, Ontic.Repos, Keyword.replace!(repos, :roots, repo_roots)

  # Secrets come from files in ~/.config/ontic (mode 600), never from an op
  # command, so a reboot needs no Touch ID (ontic.access.req.secrets_at_rest).
  # A missing file stops the boot with a message that names it.
  read_secret! = fn name, maker ->
    path = Path.join(config_dir, name)

    case File.read(path) do
      {:ok, contents} ->
        case String.trim(contents) do
          "" -> raise "Ontic cannot boot: #{path} is empty. #{maker}"
          value -> value
        end

      {:error, reason} ->
        raise "Ontic cannot boot: #{path} is missing (#{:file.format_error(reason)}). #{maker}"
    end
  end

  # The release connects as ontic_app; migrations run as ontic_owner through
  # Ontic.Release. PGHOST (a host or a socket dir) and PGPORT pick the server,
  # localhost:5432 by default.
  local_database = System.get_env("ONTIC_LOCAL_DATABASE")

  # A launcher from before SQLite would put an empty database in place of its data.
  if sqlite? and local_database not in [nil, ""] and System.get_env("PGHOST") do
    raise "This launcher keeps its data in Postgres. Install the newest Ontic, then run its ontic update"
  end

  database =
    if starter? and local_database not in [nil, ""] do
      config :ontic, :setup_mode, :launcher
      local_database
    else
      "ontic_prod"
    end

  database_endpoint =
    case System.get_env("PGHOST") do
      "/" <> _ = dir -> [socket_dir: dir]
      host when host in [nil, ""] -> [hostname: "localhost"]
      host -> [hostname: host]
    end

  store =
    if sqlite? do
      [database: Path.join(roots[:state], "ontic.db")]
    else
      database_endpoint ++
        [
          port: String.to_integer(System.get_env("PGPORT", "5432")),
          username: "ontic_app",
          password:
            read_secret!.(
              "ontic_app.password",
              "bin/ontic-db-setup writes it with the ontic_app role."
            ),
          database: database
        ]
    end

  # On SQLite these only read, and each keeps memory of its own (Ontic.Repo.Pool).
  pool_size = System.get_env("POOL_SIZE", if(sqlite?, do: "4", else: "20"))
  config :ontic, Ontic.Repo, store ++ [pool_size: String.to_integer(pool_size)]

  # bin/ontic-tailnet writes the tailnet node's URL and the owner's tailnet
  # login. Neither is a secret, and both may be missing until it runs. An
  # empty or missing login matches no request through the tailnet
  # (ontic.access.req.tailnet_login_required).
  read_tailnet = fn name ->
    case File.read(Path.join(config_dir, name)) do
      {:ok, contents} -> String.trim(contents)
      {:error, _reason} -> ""
    end
  end

  tailnet_origins =
    case read_tailnet.("tailnet_url") do
      "" -> []
      url -> [url]
    end

  proxy =
    if System.get_env("ONTIC_ACCESS_MODE") == "trusted_proxy" and
         System.get_env("ONTIC_STAGE_MODE") not in ["1", "quiet"] do
      OnticWeb.Plugs.TrustedProxy.config!(
        System.fetch_env!("ONTIC_PROXY_ORIGINS"),
        read_secret!.("proxy_token", "Provide the ingress credential.")
      )
    end

  proxy_origins = if proxy, do: proxy.origins, else: []

  config :ontic, OnticWeb.Plugs.TailnetUser,
    local_only: true,
    trusted_proxy: proxy,
    login: read_tailnet.("tailnet_login")

  # Both endpoints bind loopback only (ontic.access.req.loopback_listeners),
  # whatever port BROWSER_PORT and AGENT_PORT name. The LiveView socket takes
  # both loopback origins, the tailnet URL and explicitly enabled proxy origins
  # (ontic.access.req.socket_origins).
  browser_port = String.to_integer(System.get_env("BROWSER_PORT", "4848"))

  loopback_origins = ["http://127.0.0.1:#{browser_port}", "http://localhost:#{browser_port}"]

  config :ontic, OnticWeb.Endpoint,
    url: [host: "127.0.0.1", port: browser_port, scheme: "http"],
    http: [ip: {127, 0, 0, 1}, port: browser_port],
    check_origin: loopback_origins ++ tailnet_origins ++ proxy_origins,
    secret_key_base:
      read_secret!.("secret_key_base", "bin/ontic-ship writes it on the first ship.")

  # The LaunchAgent sets ONTIC_LOG_FILE. Without it (bin/ontic eval in the ship
  # job) logs go to stdout, which the job's log keeps.
  cond do
    System.get_env("ONTIC_LOG_FORMAT") == "journal" ->
      config :logger, :default_formatter,
        format: "[$level] $metadata$message\n",
        colors: [enabled: false]

    log_file = System.get_env("ONTIC_LOG_FILE") ->
      config :logger, :default_handler,
        config: [
          file: String.to_charlist(log_file),
          max_no_bytes: 5_000_000,
          max_no_files: 3
        ]

    true ->
      :ok
  end

  # The nightly backup at 03:30, the Claude protocol canary at 03:50,
  # Ontic's own model's project sweep at 04:10 (Ontic.House.sweep/0) and the
  # worktree sweep at 04:40 (ontic.worktrees.put_away), host local time, and
  # home's bw and Slack refresh every 5 minutes
  # (ontic.attention.refresh_cadence). Ontic.Ops.LocalZone reads the OS's
  # zone, DST included, with no tz dependency.
  config :elixir, :time_zone_database, Ontic.Ops.LocalZone

  native? =
    starter? and is_nil(profiles_root) and
      not Keyword.has_key?(Application.get_env(:ontic, Ontic.Runtime.Profiles, []), :root)

  canary = if native?, do: [], else: [{"50 3 * * *", Ontic.Jobs.ProtocolCanary}]

  config :ontic, Oban,
    plugins: [
      Oban.Plugins.Pruner,
      {Oban.Plugins.Cron,
       crontab:
         [
           {"30 3 * * *", Ontic.Jobs.Backup}
         ] ++
           canary ++
           [
             {"*/2 * * * *", Ontic.Jobs.ReliabilitySweep},
             {"*/5 * * * *", Ontic.Jobs.AttentionRefresh},
             {"*/5 * * * *", Ontic.Jobs.SharedSync},
             {"10 4 * * *", Ontic.Jobs.House, args: %{task: "sweep"}},
             {"40 4 * * *", Ontic.Jobs.WorktreeSweep},
             {"5,35 5,6 * * *", Ontic.Jobs.HistoryLists},
             {"15,45 5,6 * * *", Ontic.Jobs.DatabaseShrink},
             {"55 * * * *", Ontic.Jobs.BillingRead},
             {"20,50 * * * *", Ontic.Jobs.WorktreeSweep, args: %{only: "merged"}},
             {"*/15 * * * *", Ontic.Jobs.WorktreeSweep, args: %{only: "trash"}}
           ],
       timezone: Ontic.Ops.LocalZone.name()}
    ]

  # A Mac's .env in a put-away worktree could not come back (ontic.worktrees.trash).
  config :ontic, Ontic.Worktrees.Trash, whole: linux?

  # Every board of host.json, in the domain the owner gave it there, whatever the
  # instance file says. A path starts at the home folder, unless it is absolute.
  host_boards = fn boards ->
    for {path, domain} <- boards, do: {Path.expand(path, home), domain}
  end

  if starter? do
    boards =
      System.get_env("ONTIC_BW_BOARDS", "")
      |> String.split(":", trim: true)
      |> Enum.uniq()
      |> Enum.map(fn
        "/" <> _ = path -> {path, :personal}
        _ -> raise "ONTIC_BW_BOARDS requires absolute paths"
      end)

    boards = if :personal in instance.domains, do: boards, else: []

    config :ontic, Ontic.Bw,
      boards: Enum.uniq(boards ++ host_boards.(Ontic.Compat.HostDefaults.boards()))
  else
    # :auto probes look_cache through Ontic.Look.Cache.loaded?/0 and
    # secret_scan through secret-scan, now that A2 defines both, and reads
    # protocol_canary from Ontic.Canary.latest/1, now that C2 defines it, and
    # acceptance_running from Ontic.Evals.running?/0, now that V defines it.
    config :ontic, Ontic.Ops.Health,
      look_cache: :auto,
      secret_scan: :auto,
      protocol_canary: :auto,
      acceptance_running: :auto,
      shims:
        for(
          {_harness, name} <- shim_names,
          do: Path.join(home, Ontic.Compat.HostDefaults.shim(name))
        ),
      mcpd_url: "http://127.0.0.1:7425/healthz"

    # The bw boards agents may use: Ontic's own and the two work boards linked
    # to Jira. The owner adds others with one tap on home.
    config :ontic, Ontic.Bw, boards: host_boards.(Ontic.Instances.Config.host().boards())

    # Diagnose reads Ontic's main checkout: it has the git history, and it is
    # Ontic's bw board. bin/ontic-ship compiles in a git archive extract under
    # ~/.cache, which has neither (ontic.web.shell.req.diagnose_thread).
    config :ontic, Ontic.Diagnose, repo: Path.join(home, Ontic.Compat.HostDefaults.diagnose())
  end

  # Grok has no agent shim yet, so sessions run the installed binary by its
  # absolute path (ontic.harness.acp.req.grok_launch). Whether it is there and on is
  # asked while Ontic runs (Ontic.Instances.Harnesses).
  config :ontic, Ontic.Runtime.Launch, grok: Path.join(home, ".local/bin/grok")

  # The nightly backup dumps the Postgres this host's instance file names.
  config :ontic, Ontic.Jobs.Backup, port: instance.pg_port

  if starter? do
    config :ontic, Ontic.Jobs.Backup,
      host: System.get_env("PGHOST", "localhost"),
      port: String.to_integer(System.get_env("PGPORT", "#{instance.pg_port}")),
      require_peer: System.get_env("PGREQUIREPEER"),
      connect_timeout: System.get_env("PGCONNECT_TIMEOUT"),
      database: database
  end

  # Every child process runs under erlexec's port program, and macOS ties a
  # privacy answer for that ad-hoc signed program to its path and code hash.
  # bin/ontic-ship keeps one copy at a path no release owns, so the answers
  # carry across ships (ontic.deploy.req.stable_exec_port). erlexec runs that
  # copy when it holds this release's bytes, and the release's own otherwise.
  stable_exec_port = Path.join(home, ".local/lib/ontic/bin/exec-port")
  own_exec_port = Path.join(:code.priv_dir(:erlexec), "exec-port")

  unless linux? do
    case {File.read(stable_exec_port), File.read(own_exec_port)} do
      {{:ok, bytes}, {:ok, bytes}} ->
        config :erlexec, portexe: String.to_charlist(stable_exec_port)

      {stable, _own} ->
        why =
          if match?({:ok, _}, stable), do: "holds another erlexec's exec-port", else: "is missing"

        IO.puts(
          :stderr,
          "ontic: #{stable_exec_port} #{why}, so erlexec runs #{own_exec_port}, " <>
            "which macOS may ask about again"
        )
    end
  end
end

lane = config_env() == :dev && System.get_env("ONTIC_LANE")

# ONTIC_STAGE_MODE=1 boots a candidate beside the live Ontic, with session
# recovery. ONTIC_STAGE_MODE=quiet boots only what signing in and reading need
# (Ontic.Application.quiet?/0). A typo must not boot everything.
stage_mode = config_env() == :prod && System.get_env("ONTIC_STAGE_MODE")
quiet? = stage_mode == "quiet"
stage? = quiet? or stage_mode == "1"

unless stage? or stage_mode in [false, nil, "", "0"] do
  raise "ONTIC_STAGE_MODE is 1 or quiet, not #{inspect(stage_mode)}"
end

if lane do
  root = System.fetch_env!("ONTIC_LANE_ROOT")
  port = String.to_integer(System.fetch_env!("PORT"))
  unless port in 4100..4798//2 and agent_port == port + 1, do: raise("invalid lane ports")

  config :ontic,
         Ontic.Paths,
         for(
           key <- [:lib, :state, :config, :logs, :downloads, :vault],
           do: {key, Path.join(root, Atom.to_string(key))}
         )

  config :ontic, Ontic.Repos, roots: []
  config :ontic, :start_background, false
  # bin/preview's lane, whose sign-in page has a button in place of the password.
  config :ontic, :preview, lane == "preview"
end

if stage? or lane do
  config :ontic, Oban, queues: false, plugins: false
  config :ontic, Ontic.House, enabled: false
  config :ontic, :github_accounts, %{}
  config :ontic, Ontic.Bw, boards: []
  config :ontic, OnticWeb.Plugs.TailnetUser, login: ""
  config :ontic, Ontic.Ops.Health, mcpd_url: nil
end

if stage? do
  # Only the isolated lane rehearsal should recover sessions.
  mode = if System.get_env("ONTIC_LOCAL_DATABASE"), do: false, else: :stage
  config :ontic, :start_background, if(quiet?, do: :quiet, else: mode)
end

if quiet? do
  config :ontic, Ontic.Ops.Health, shims: []
  config :req, :default_options, adapter: Ontic.Ops.NoRequests
end

if config_env() == :prod do
  config :ontic, Ontic.Updates.Starter,
    root: System.get_env("ONTIC_STARTER_ROOT"),
    key: System.get_env("ONTIC_UPDATE_KEY")
end

# The last thing here, since everything above reads these. A command of bin/ontic, such
# as its eval, needs them for as long as it runs and serves no pages.
if config_env() == :prod and System.get_env("PHX_SERVER") do
  config :ontic, :own_folders, Ontic.Runtime.ChildEnv.forget_own_places()
end
