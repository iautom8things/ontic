defmodule Ontic.Ops.BootSecretsTest do
  # config/runtime.exs as the release boots it: secrets from files in
  # ~/.config/ontic, never from op. HOME and PATH move to a tmp dir, so the
  # module runs alone.
  # async: false -- moves OS HOME/PATH/ONTIC_LOG_FILE to read config/runtime.exs
  use ExUnit.Case, async: false

  @moduletag :ops

  import ExUnit.CaptureIO

  @values %{
    "secret_key_base" => "CANARY-SKB-" <> String.duplicate("s", 64),
    "ops.key" => "CANARY-OPS-KEY",
    "ontic_app.password" => "CANARY-PG-APP",
    "tailnet_login" => "owner@example.com"
  }

  setup do
    home = Ontic.TestTmp.dir!("boot-home")
    config = Path.join(home, ".config/ontic")
    File.mkdir_p!(config)

    for {name, value} <- @values do
      File.write!(Path.join(config, name), value <> "\n")
      File.chmod!(Path.join(config, name), 0o600)
    end

    Ontic.InstanceFixture.write!(home)

    bin = Path.join(home, "bin")
    File.mkdir_p!(bin)
    op_log = Path.join(home, "op.log")
    File.write!(Path.join(bin, "op"), "#!/bin/sh\necho \"op $*\" >> #{op_log}\n")
    File.chmod!(Path.join(bin, "op"), 0o755)

    {:ok, home: home, config: config, bin: bin, op_log: op_log}
  end

  # The secrets a boot cannot do without, and how it reaches the database.
  if Application.compile_env(:ontic, :db, :postgres) == :sqlite do
    @required ["secret_key_base"]
    defp database(home), do: %{database: Path.join(home, ".local/state/ontic/ontic.db")}
  else
    @required ["secret_key_base", "ontic_app.password"]

    defp database(_home) do
      Map.put(
        %{username: "ontic_app", database: "ontic_prod"},
        :password,
        @values["ontic_app.password"]
      )
    end
  end

  defp read_prod(home, bin) do
    Ontic.InstanceFixture.runtime(home, %{"PATH" => bin <> ":" <> System.fetch_env!("PATH")})
  end

  @tag skip: Ontic.DataCase.only(:sqlite)
  @tag spec: "ontic.access.req.sqlite_no_owner"
  test "a SQLite build boots with no database password, on a file in the state folder", %{
    home: home,
    bin: bin,
    config: config
  } do
    File.rm!(Path.join(config, "ontic_app.password"))
    repo = read_prod(home, bin)[:ontic][Ontic.Repo]
    assert String.ends_with?(repo[:database], "/.local/state/ontic/ontic.db")
    refute Keyword.has_key?(repo, :username)
    refute Keyword.has_key?(repo, :password)
  end

  @tag spec: "ontic.access.req.secrets_at_rest"
  @tag spec: "ontic.deploy.req.healthz_fields"
  @tag spec: "ontic.access.req.loopback_listeners"
  @tag spec: "ontic.deploy.req.launch_agent"
  test "boot reads secrets from files without op, configures health probes, loopback ports, and log rotation",
       %{home: home, bin: bin, op_log: op_log} do
    saved = Map.new(~w(BROWSER_PORT AGENT_PORT ONTIC_LOG_FILE), &{&1, System.get_env(&1)})

    try do
      for name <- Map.keys(saved), do: System.delete_env(name)
      prod = read_prod(home, bin)
      ontic = prod[:ontic]

      assert ontic[OnticWeb.Endpoint][:secret_key_base] == @values["secret_key_base"]

      assert Map.new(Keyword.take(ontic[Ontic.Repo], [:username, :password, :database])) ==
               database(home)

      assert ontic[OnticWeb.Plugs.TailnetUser][:login] == "owner@example.com"
      refute File.exists?(op_log)

      health = ontic[Ontic.Ops.Health]
      assert health[:look_cache] == :auto
      assert health[:secret_scan] == :auto

      assert ontic[OnticWeb.Endpoint][:http] == [ip: {127, 0, 0, 1}, port: 4848]
      assert ontic[OnticWeb.AgentEndpoint][:http] == [ip: {127, 0, 0, 1}, port: 4849]

      System.put_env("BROWSER_PORT", "5848")
      System.put_env("AGENT_PORT", "5849")
      System.put_env("ONTIC_LOG_FILE", "/Users/example/Library/Logs/ontic/ontic.log")
      prod = read_prod(home, bin)
      ontic = prod[:ontic]

      assert ontic[OnticWeb.Endpoint][:http] == [ip: {127, 0, 0, 1}, port: 5848]

      assert MapSet.new(ontic[OnticWeb.Endpoint][:check_origin]) ==
               MapSet.new(["http://127.0.0.1:5848", "http://localhost:5848"])

      assert ontic[OnticWeb.AgentEndpoint][:http] == [ip: {127, 0, 0, 1}, port: 5849]

      handler = prod[:logger][:default_handler][:config]
      assert handler[:file] == ~c"/Users/example/Library/Logs/ontic/ontic.log"
      assert handler[:max_no_bytes] == 5_000_000
      assert handler[:max_no_files] == 3
    after
      for {name, value} <- saved,
          do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
    end
  end

  @tag spec: "ontic.access.req.secrets_at_rest"
  @tag spec: "ontic.platform.instance_config"
  test "missing secrets or a missing/invalid instance file fail closed without leaking values",
       %{home: home, config: config, bin: bin} do
    for name <- @required do
      path = Path.join(config, name)
      saved = File.read!(path)
      File.rm!(path)

      error = assert_raise RuntimeError, fn -> read_prod(home, bin) end

      assert error.message =~ "Ontic cannot boot: #{path} is missing"
      for {_name, value} <- @values, do: refute(error.message =~ value)
      File.write!(path, saved)
    end

    path = Ontic.InstanceFixture.write!(home, %{"seed_set" => "bench"})
    error = assert_raise RuntimeError, fn -> read_prod(home, bin) end
    assert error.message =~ "Ontic cannot boot: #{path} has a seed_set other than"

    File.rm!(path)
    error = assert_raise RuntimeError, fn -> read_prod(home, bin) end
    assert error.message =~ "Ontic cannot boot: #{path} is missing"
  end

  @tag spec: "ontic.platform.instance_config"
  test "home and work instance files drive shims, boards, Grok, backup port and focus",
       %{home: home, bin: bin} do
    home_ontic = read_prod(home, bin)[:ontic]

    assert home_ontic[Ontic.Instances.Config][:seed_set] == :home
    assert length(home_ontic[Ontic.Ops.Health][:shims]) == 3
    assert {Path.join(home, "dev/home/ontic"), :personal} in home_ontic[Ontic.Bw][:boards]
    assert home_ontic[Ontic.Runtime.Launch][:grok] == Path.join(home, ".local/bin/grok")
    assert home_ontic[Ontic.Jobs.Backup][:port] == 5432

    alias_path = Path.join(home, ".config/ontic/fleet-host-alias")
    File.mkdir_p!(Path.dirname(alias_path))
    File.write!(alias_path, "annex\n")

    Ontic.InstanceFixture.write!(home, %{
      "domains" => ["work"],
      "seed_set" => "work",
      "enabled_harnesses" => ["claude"],
      "pg_port" => 5433
    })

    work_ontic = read_prod(home, bin)[:ontic]

    assert work_ontic[Ontic.Instances.Config][:name] == "annex"
    assert work_ontic[Ontic.Instances.Config][:domains] == [:work]

    # The file's list decides neither: what is installed and on is asked while Ontic runs.
    assert work_ontic[Ontic.Ops.Health][:shims] == home_ontic[Ontic.Ops.Health][:shims]
    assert work_ontic[Ontic.Runtime.Launch] == home_ontic[Ontic.Runtime.Launch]

    # Every board of the host file, in its own domain.
    assert work_ontic[Ontic.Bw][:boards] == [
             {Path.join(home, "dev/home/ontic"), :personal},
             {Path.join(home, "dev/work/birch"), :work},
             {Path.join(home, "dev/work/cedar"), :work}
           ]

    assert work_ontic[Ontic.Jobs.Backup][:port] == 5433
  end

  @tag spec: "ontic.access.req.secrets_at_rest"
  @tag spec: "ontic.deploy.req.migrate_before_flip"
  test "migrations connect as ontic_owner with the password file, and a missing file names only its path",
       %{config: config} do
    File.write!(Path.join(config, "ontic_owner.password"), "CANARY-PG-OWNER\n")

    owner =
      Ontic.Release.owner_config(
        [username: "ontic_app", password: "x", database: "ontic_prod"],
        config
      )

    assert owner[:username] == "ontic_owner"
    assert owner[:password] == "CANARY-PG-OWNER"
    assert owner[:database] == "ontic_prod"

    File.rm!(Path.join(config, "ontic_owner.password"))
    error = assert_raise File.Error, fn -> Ontic.Release.owner_config([], config) end
    assert Exception.message(error) =~ "ontic_owner.password"
  end

  # Only macOS ties a privacy answer to the program's path.
  if :os.type() != {:unix, :darwin}, do: @tag(skip: "macOS exec-port")
  @tag spec: "ontic.deploy.req.stable_exec_port"
  test "erlexec uses a matching stable exec-port copy and falls back with a warning when missing or mismatched",
       %{home: home, bin: bin} do
    own = Path.join(:code.priv_dir(:erlexec), "exec-port")
    stable = Path.join(home, ".local/lib/ontic/bin/exec-port")
    File.mkdir_p!(Path.dirname(stable))

    stderr = capture_io(:stderr, fn -> send(self(), {:config, read_prod(home, bin)}) end)
    assert_received {:config, config}
    assert config[:erlexec][:portexe] == nil
    assert stderr =~ "#{stable} is missing, so erlexec runs #{own}"

    File.write!(stable, "another erlexec")
    stderr = capture_io(:stderr, fn -> send(self(), {:config, read_prod(home, bin)}) end)
    assert_received {:config, config}
    assert config[:erlexec][:portexe] == nil
    assert stderr =~ "#{stable} holds another erlexec's exec-port"

    File.cp!(own, stable)
    assert read_prod(home, bin)[:erlexec][:portexe] == String.to_charlist(stable)
  end

  @tag spec: "ontic.backfill.interrupted_chunk_runs_once"
  @tag spec: "ontic.backfill.scn.queue_and_lifeline_config"
  @tag spec: "ontic.backfill.refresh_on_ask_only"
  @tag spec: "ontic.backfill.scn.no_scheduled_refresh"
  @tag spec: "ontic.backfill.consolidate_once_proposes"
  test "backfill queue config sets concurrency and lifeline past turn timeout with no scheduled refresh",
       %{home: home, bin: bin} do
    rescue_after = fn config ->
      {n, unit} = config[:lifeline][:rescue_after]
      to_timeout([{String.trim_trailing(to_string(unit), "s") |> String.to_existing_atom(), n}])
    end

    test_config = Application.fetch_env!(:ontic, Oban)
    prod_config = "config/config.exs" |> Config.Reader.read!(env: :prod) |> get_in([:ontic, Oban])

    for config <- [test_config, prod_config] do
      assert config[:queues][:backfill] == 4
      assert rescue_after.(config) > Ontic.Backfill.Extractor.turn_timeout()
    end

    prod_oban = read_prod(home, bin)[:ontic][Oban]
    refute Keyword.has_key?(prod_oban, :lifeline)

    {Oban.Plugins.Cron, cron} = List.keyfind(prod_oban[:plugins], Oban.Plugins.Cron, 0)
    workers = Enum.map(cron[:crontab], &elem(&1, 1))

    refute Enum.any?(
             workers,
             &String.starts_with?(inspect(&1), [
               "Ontic.Jobs.Backfill",
               "Ontic.Backfill",
               "Ontic.Sources"
             ])
           )

    children =
      for {id, _pid, _type, modules} <- Supervisor.which_children(Ontic.Supervisor),
          do: inspect({id, modules})

    refute Enum.any?(children, &(&1 =~ ~r/Backfill|Sources/))
  end
end
