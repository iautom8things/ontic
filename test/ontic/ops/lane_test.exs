defmodule Ontic.Ops.LaneTest do
  # async: false -- reads runtime.exs with process-wide lane settings
  use ExUnit.Case, async: false

  @moduletag :ops
  @moduletag spec: "ontic.deploy.req.lanes"

  defp env(name, value) do
    previous = System.get_env(name)
    set(name, value)
    on_exit(fn -> set(name, previous) end)
  end

  defp set(name, nil), do: System.delete_env(name)
  defp set(name, value), do: System.put_env(name, value)

  @sqlite Application.compile_env(:ontic, :db, :postgres) == :sqlite

  if @sqlite,
    do: defp(pool_size(_n), do: 1),
    else: defp(pool_size(n), do: n)

  defp read(file, mode),
    do: Config.Reader.read!("config/#{file}.exs", env: mode, target: :host)[:ontic]

  test "lanes reject invalid identifiers, isolate partitioned test DBs, and keep dev paths private" do
    home = Ontic.TestTmp.dir!("lane")

    for bad <-
          ~w(prod dev test main live postgres ontic_x) ++
            ["", "a", "a.b", "ab-c", "aB", "123", String.duplicate("x", 33)] do
      env("ONTIC_LANE", bad)
      assert_raise RuntimeError, ~r/invalid ONTIC_LANE/, fn -> read("test", :test) end
      assert_raise RuntimeError, ~r/invalid ONTIC_LANE/, fn -> read("dev", :dev) end

      assert {_, 2} =
               System.cmd(Path.expand("bin/ontic-lane"), ["up", bad],
                 env: [{"ONTIC_LANE_HOME", home}],
                 stderr_to_stdout: true
               )
    end

    assert File.ls!(home) == []

    env("ONTIC_LANE", nil)
    env("MIX_TEST_PARTITION", nil)
    env("ONTIC_TEST_POOL_SIZE", nil)
    assert read("test", :test)[Ontic.Repo][:database] == "ontic_test"
    assert read("dev", :dev)[Ontic.Repo][:database] == "ontic_dev"
    env("MIX_TEST_PARTITION", "3")
    assert read("test", :test)[Ontic.Repo][:database] == "ontic_test3"
    env("ONTIC_LANE", "abc_12")
    env("MIX_TEST_PARTITION", nil)
    assert read("test", :test)[Ontic.Repo][:database] == "ontic_test_abc_12_1"
    assert read("test", :test)[Ontic.Repo][:pool_size] == pool_size(8)
    env("ONTIC_TEST_POOL_SIZE", "6")
    assert read("test", :test)[Ontic.Repo][:pool_size] == pool_size(6)

    for i <- 1..4 do
      env("MIX_TEST_PARTITION", to_string(i))
      assert read("test", :test)[Ontic.Repo][:database] == "ontic_test_abc_12_#{i}"
    end

    env("MIX_TEST_PARTITION", "5")
    assert_raise RuntimeError, ~r/partition/, fn -> read("test", :test) end
    env("ONTIC_DEV_DATABASE", "override")
    assert_raise RuntimeError, ~r/conflict/, fn -> read("dev", :dev) end
    env("ONTIC_DEV_DATABASE", nil)
    env("MIX_TEST_PARTITION", nil)

    root = Ontic.TestTmp.dir!("dev")
    env("ONTIC_LANE", "dev_a")
    env("ONTIC_LANE_ROOT", root)
    env("PORT", "4100")
    env("AGENT_PORT", "4101")
    assert read("dev", :dev)[Ontic.Repo][:database] == "ontic_dev_dev_a"
    config = read("runtime", :dev)

    for key <- ~w(lib state config logs downloads vault)a do
      assert config[Ontic.Paths][key] == Path.join(root, Atom.to_string(key))
    end

    assert config[Ontic.Repos][:roots] == []
    assert config[:start_background] == false
    assert config[Oban][:queues] == false
    assert config[Oban][:plugins] == false
    assert config[Ontic.House][:enabled] == false
    assert config[:github_accounts] == %{}
    assert config[Ontic.Bw][:boards] == []
    assert config[OnticWeb.Plugs.TailnetUser][:login] == ""
    assert {:error, {:failing, "Refused mcpd on port 7425" <> _}} = Ontic.Mcpd.HTTP.list_cards([])

    assert Ontic.Application.children(:stage) ==
             Ontic.Application.children(false) ++
               [Ontic.Runtime.Recovery, Ontic.Ops.FileServerWatch]
  end

  @tag spec: "ontic.platform.quiet_boot"
  test "a quiet boot starts no background work, runs no job and sends no request" do
    home = Ontic.TestTmp.dir!("quiet")
    config = Path.join(home, ".config/ontic")
    File.mkdir_p!(config)
    File.write!(Path.join(config, "secret_key_base"), String.duplicate("k", 64))
    File.write!(Path.join(config, "ontic_app.password"), "for-tests")
    Ontic.InstanceFixture.write!(home)

    boot = fn mode ->
      base = Config.Reader.read!("config/config.exs", env: :prod, target: :host)
      env = %{"ONTIC_STAGE_MODE" => mode, "ONTIC_LOCAL_DATABASE" => nil}
      Config.Reader.merge(base, Ontic.InstanceFixture.runtime(home, env))
    end

    quiet = boot.("quiet")
    assert quiet[:ontic][:start_background] == :quiet
    assert quiet[:ontic][Ontic.House][:enabled] == false
    assert quiet[:ontic][:github_accounts] == %{}
    assert quiet[:ontic][Ontic.Bw][:boards] == []
    assert quiet[:ontic][Ontic.Ops.Health][:mcpd_url] == nil
    assert quiet[:ontic][Ontic.Ops.Health][:shims] == []

    # No queue takes a job. Staging, pruning and the rescue of a job left
    # executing need a leader, and this peer is none.
    oban = Oban.Config.new(quiet[:ontic][Oban])
    assert {oban.queues, oban.plugins} == {[], []}
    assert oban.peer == {Oban.Peers.Isolated, [leader?: false]}

    assert Ontic.Application.children(:quiet) == Ontic.Application.children(false)

    adapter = quiet[:req][:default_options][:adapter]
    assert {:error, error} = Req.get("http://127.0.0.1:1", adapter: adapter)
    assert Exception.message(error) =~ "sends no requests"

    assert boot.("1")[:ontic][:start_background] == :stage
    assert boot.(nil)[:ontic][:start_background] == true
    assert_raise RuntimeError, ~r/ONTIC_STAGE_MODE is 1 or quiet/, fn -> boot.("Quiet") end
  end

  # Mix compiles the whole app when a value here is not the one of the last build.
  test "the compile-time config of tests names nothing of one run" do
    refute inspect(read("test", :test), limit: :infinity, printable_limit: :infinity) =~
             Path.basename(Ontic.TestTmp.run_root())
  end

  @tag spec: "ontic.platform.worktree_databases"
  test "a linked worktree gets its own databases and ports, unless a lane or an override names them" do
    for name <- ~w(ONTIC_LANE ONTIC_DEV_DATABASE MIX_TEST_PARTITION PORT AGENT_PORT),
        do: env(name, nil)

    runtime = Path.expand("config/runtime.exs")
    dir = Ontic.TestTmp.dir!("linked")
    git = Path.join(dir, "main/.git/worktrees/x")
    File.mkdir_p!(git)

    read = fn mode ->
      config =
        File.cd!(dir, fn -> Config.Reader.read!(runtime, env: mode, target: :host)[:ontic] end)

      {config[Ontic.Repo][:database], config[OnticWeb.Endpoint][:http][:port],
       config[OnticWeb.AgentEndpoint][:http][:port]}
    end

    # A checkout's SQLite file is in its own folder, so its name stays the same.
    file = Path.expand("tmp/ontic_dev.db")
    assert read.(:dev) == {if(@sqlite, do: file, else: "ontic_dev"), 4000, 4001}
    of_run = if @sqlite, do: Path.join(Ontic.TestTmp.run_root(), "sqlite/ontic.db")
    assert read.(:test) == {of_run, nil, 4003}

    File.write!(Path.join(dir, ".git"), "gitdir: #{git}\n")
    assert {database, port, agent_port} = read.(:dev)
    assert port in 20_000..29_998//2 and agent_port == port + 1

    if @sqlite do
      assert database == file
      assert read.(:test) == {of_run, nil, 4003}
    else
      assert "ontic_dev_wt" <> <<number::binary-size(9)>> = database
      assert read.(:test) == {"ontic_test_wt" <> number, nil, 4003}

      env("MIX_TEST_PARTITION", "2")
      assert {"ontic_test_wt" <> ^number <> "2", _, _} = read.(:test)
    end

    env("ONTIC_DEV_DATABASE", "mine")
    env("PORT", "4100")
    env("AGENT_PORT", "4101")
    assert read.(:dev) == {"mine", 4100, 4101}

    env("ONTIC_LANE", "abc_12")
    assert {^of_run, _, _} = read.(:test)
  end
end
