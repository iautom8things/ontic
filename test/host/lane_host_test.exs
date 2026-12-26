defmodule Ontic.Host.LaneTest do
  use ExUnit.Case, async: true

  @moduletag :host
  @moduletag timeout: 600_000
  @cli Path.expand("bin/ontic-lane")

  defp lane(args, opts) do
    System.cmd(@cli, args, [stderr_to_stdout: true] ++ opts)
  end

  defp name, do: "probe_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

  @tag spec: "ontic.deploy.req.lanes"
  test "the dev build refuses the live port before it reads credentials" do
    root = Ontic.TestTmp.dir!("dev-lane")

    env = [
      {"MIX_ENV", "dev"},
      {"ONTIC_LANE", name()},
      {"ONTIC_LANE_ROOT", root},
      {"PORT", "4100"},
      {"AGENT_PORT", "4101"},
      {"PHX_SERVER", nil}
    ]

    code = ~S"""
    {:error, {:failing, "Refused mcpd on port 7425" <> _}} = Ontic.Mcpd.HTTP.list_cards([])
    System.delete_env("ONTIC_LANE")
    System.put_env("ONTIC_STAGE_MODE", "1")
    {:error, {:failing, "Refused mcpd on port 7425" <> _}} = Ontic.Mcpd.HTTP.list_cards([])
    """

    {output, rc} =
      System.cmd("mix", ["run", "--no-start", "-e", code], env: env, stderr_to_stdout: true)

    assert rc == 0, output
  end

  defp checkout(home, id, peer) do
    dir = Ontic.TestTmp.board!(Path.join(home, id), beadwork: false)
    File.mkdir_p!(Path.join(dir, "test"))

    for entry <-
          ~w(.tool-versions mix.exs mix.lock deps config bin priv lib test/lint test/ontic test/support test/fixtures) do
      File.ln_s!(Path.expand(entry), Path.join(dir, entry))
    end

    File.mkdir_p!(Path.join(dir, "_build"))
    # GNU cp clones by itself where the disk can.
    copy = if :os.type() == {:unix, :darwin}, do: "-cR", else: "-R"
    {_, 0} = System.cmd("cp", [copy, "_build/test", Path.join(dir, "_build/test")])

    File.write!(Path.join(dir, "test/test_helper.exs"), """
    Code.require_file(#{inspect(Path.expand("test/test_helper.exs"))})
    partition = System.fetch_env!("MIX_TEST_PARTITION")
    {status, 0} = System.cmd(#{inspect(@cli)}, ["status", #{inspect(peer)}])
    File.write!("observed-" <> partition, Jason.encode!(%{
      db: Ontic.Repo.config()[:database], tmp: Ontic.TestTmp.run_root(),
      peer_running: Jason.decode!(status)["live"],
      server: System.get_env("PHX_SERVER")
    }))
    """)

    dir
  end

  @tag spec: "ontic.deploy.req.lanes"
  test "overlapping partitioned runs keep separate leases and teardown preserves the other database" do
    a = name()
    b = name()
    home = Ontic.TestTmp.dir!("parallel")

    opts = [
      env: [
        {"ONTIC_LANE_HOME", home},
        {"PARTITIONS", "2"},
        {"MAX_CASES", "4"},
        {"PHX_SERVER", "1"},
        {"SKIP_COMPILE", "1"}
      ]
    ]

    checkouts = %{
      a => Keyword.put(opts, :cd, checkout(home, a, b)),
      b => Keyword.put(opts, :cd, checkout(home, b, a))
    }

    on_exit(fn -> for {id, options} <- checkouts, do: lane(["down", id], options) end)

    # Wait for both runners to release their locks before any assertion can
    # fail and trigger teardown.
    runs =
      Task.async_stream(
        [a, b],
        fn id ->
          lane(
            ["test", id, "test/lint/test_children_test.exs", "test/ontic/mcpd/client_test.exs"],
            checkouts[id]
          )
        end,
        timeout: :infinity
      )
      |> Enum.to_list()

    [left, right] =
      Enum.zip_with([a, b], runs, fn id, {:ok, {log, rc}} ->
        assert rc == 0, log
        assert log =~ "Partitioned suite (2 partitions)"
        {json, 0} = lane(["status", id], checkouts[id])
        Jason.decode!(json)
      end)

    for lease <- [left, right] do
      refute lease["live"]
      refute lease["drift"]
    end

    refute left["browser_port"] == right["browser_port"]
    refute left["root"] == right["root"]
    refute left["worktree"] == right["worktree"]

    observations =
      for {id, options} <- checkouts, part <- 1..2 do
        file = Path.join(options[:cd], "observed-#{part}")
        observed = Jason.decode!(File.read!(file))
        assert observed["db"] == "ontic_test_#{id}_#{part}"
        refute observed["server"]
        observed
      end

    assert Enum.any?(observations, & &1["peer_running"])
    assert length(Enum.uniq_by(observations, & &1["tmp"])) == 4

    db = "ontic_test_#{b}_2"

    assert {_, 0} =
             System.cmd("psql", [
               "-Xq",
               "-d",
               db,
               "-c",
               "CREATE TABLE sentinel AS SELECT 42 AS value"
             ])

    assert {_, 0} = lane(["down", a], checkouts[a])

    assert {"42\n", 0} =
             System.cmd("psql", ["-XAt", "-d", db, "-c", "SELECT value FROM sentinel"])
  end

  @tag spec: "ontic.deploy.req.lanes"
  test "parallel leases, lock descriptor checks, identity checks and retryable teardown" do
    home = Ontic.TestTmp.dir!("leases")
    tree = Ontic.TestTmp.board!(Path.join(home, "checkout"), beadwork: false)
    subdir = Path.join(tree, "nested")
    File.mkdir!(subdir)
    opts = [env: [{"ONTIC_LANE_HOME", home}], cd: tree]
    names = for _ <- 1..4, do: name()

    leases =
      names
      |> Task.async_stream(&lane(["up", &1], Keyword.put(opts, :cd, subdir)), timeout: 30_000)
      |> Enum.map(fn {:ok, {json, 0}} -> Jason.decode!(json) end)

    File.rmdir!(subdir)
    assert length(Enum.uniq_by(leases, & &1["browser_port"])) == 4

    for lease <- leases do
      assert lease["browser_port"] in 4100..4798//2
      assert lease["agent_port"] == lease["browser_port"] + 1
    end

    [first, second | _] = names
    lease = hd(leases)

    {lock_out, lock_rc} =
      System.cmd(Path.expand("bin/ontic-test-partitioned"), ["--locked"],
        env:
          opts[:env] ++
            [
              {"ONTIC_LANE", first},
              {"ONTIC_LANE_ROOT", lease["root"]},
              {"ONTIC_TEST_LOCK_FD", "1"}
            ],
        stderr_to_stdout: true
      )

    assert lock_rc != 0
    assert lock_out =~ "wrong lane lock"

    metadata = Path.join(lease["root"], "lane.json")
    assert {_, 1} = lane(["up", first], Keyword.delete(opts, :cd))
    assert {_, 0} = lane(["reap"], opts)
    assert File.exists?(metadata)
    File.write!(metadata, Jason.encode!(%{lease | "pid" => String.to_integer(System.pid())}))
    assert {_, 1} = lane(["down", first], opts)
    assert {_, 1} = lane(["down", first, "--force"], opts)
    File.write!(metadata, Jason.encode!(%{lease | "databases" => ["ontic_test"]}))
    assert {_, 1} = lane(["down", first], opts)
    File.write!(metadata, Jason.encode!(lease))
    marker = Path.join(Path.dirname(lease["root"]), ".#{first}.removing")
    File.rename!(metadata, marker)
    assert {_, 0} = lane(["down", first], opts)
    refute File.exists?(marker)
    refute File.exists?(lease["root"])
    assert {_, 0} = lane(["up", first], opts)
    assert {_, 0} = lane(["down", first], opts)
    assert {_, 0} = lane(["status", second], opts)
    File.rm_rf!(tree)
    assert {_, 0} = lane(["reap"], Keyword.delete(opts, :cd))
    for lease <- leases, do: refute(File.exists?(lease["root"]))
  end

  @tag spec: "ontic.deploy.req.release_stage"
  test "only forced teardown stops an orphaned stage database" do
    id = name()
    opts = [env: [{"ONTIC_LANE_HOME", Ontic.TestTripwire.real_home()}]]
    {json, 0} = lane(["up", id], opts)
    stage = Path.join(Jason.decode!(json)["root"], "stage")
    data = Path.join(stage, "data")
    File.mkdir!(stage)

    on_exit(fn ->
      if File.exists?(Path.join(data, "postmaster.pid")) do
        System.cmd("pg_ctl", ["-D", data, "-m", "fast", "-w", "stop"])
      end

      lane(["down", id], opts)
    end)

    {_, 0} = System.cmd("initdb", ["-D", data, "--auth-local=trust", "--auth-host=reject"])

    File.write!(
      Path.join(data, "postgresql.conf"),
      "\nlisten_addresses = ''\nunix_socket_directories = '#{stage}'\n",
      [:append]
    )

    {_, 0} = System.cmd("pg_ctl", ["-D", data, "-l", Path.join(stage, "pg.log"), "-w", "start"])
    assert {_, 1} = lane(["down", id], opts)
    assert File.exists?(Path.join(data, "postmaster.pid"))
    {log, rc} = lane(["down", id, "--force"], opts)
    assert rc == 0, log
    refute File.exists?(stage)
  end

  defp stale_cluster(stage) do
    port = Port.open({:spawn_executable, System.find_executable("cat")}, [:binary])
    {:os_pid, pid} = Port.info(port, :os_pid)
    data = Path.join(stage, "data")
    File.mkdir_p!(data)
    File.write!(Path.join(data, "postmaster.pid"), "#{pid}\n#{data}\n")
    port
  end

  defp assert_unrelated_alive(port) do
    Port.command(port, "alive")
    assert_receive {^port, {:data, "alive"}}
    Port.close(port)
  end

  @tag spec: "ontic.deploy.req.release_stage"
  test "candidate recovers the synthetic session and the previous release reads its schema" do
    home = Ontic.TestTripwire.real_home()
    current = Path.join(home, ".local/lib/ontic/current")
    candidate = Ontic.TestTmp.dir!("candidate")
    env = [{"MIX_ENV", "prod"}, {"ONTIC_LANE", nil}, {"PHX_SERVER", nil}]

    for args <- [["assets.build"], ["release", "--overwrite", "--path", candidate]] do
      {log, rc} = System.cmd("mix", args, env: env, stderr_to_stdout: true)
      assert rc == 0, log
    end

    [static] = Path.wildcard(Path.join(candidate, "lib/ontic-*/priv/static"))

    {log, rc} =
      System.cmd("mix", ["phx.digest", "priv/static", "-o", static],
        env: env,
        stderr_to_stdout: true
      )

    assert rc == 0, log

    {sha, 0} = System.cmd("git", ["rev-parse", "--short=8", "HEAD"])
    File.mkdir_p!(Path.join(candidate, "share"))

    File.write!(
      Path.join(candidate, "share/release.json"),
      Jason.encode!(%{sha: String.trim(sha)})
    )

    id = name()
    opts = [env: [{"ONTIC_LANE_HOME", home}]]
    on_exit(fn -> lane(["down", id, "--force"], opts) end)
    {json, 0} = lane(["up", id], opts)
    stage = Path.join(Jason.decode!(json)["root"], "stage")
    unrelated = stale_cluster(stage)
    before = live(home, current)
    cwd = Path.expand("bin")

    args = [
      "stage",
      id,
      "--release",
      Path.relative_to(candidate, cwd, force: true),
      "--prev-release",
      Path.relative_to(current, cwd, force: true)
    ]

    {log, rc} = lane(args, Keyword.put(opts, :cd, cwd))
    assert rc == 0, log
    assert_unrelated_alive(unrelated)
    assert log =~ "Recovery: host_restarted"
    assert log =~ "previous background jobs disabled"
    assert log =~ "candidate #{String.trim(sha)} pid="
    assert log =~ "previous "
    assert length(Regex.scan(~r/health=200 login=200 browser_health=404/, log)) == 2
    assert live(home, current) == before
    refute File.exists?(stage)

    interrupt_boot(id, candidate, current, opts)
    assert live(home, current) == before
  end

  defp interrupt_boot(id, candidate, current, opts) do
    wrapper = Ontic.TestTmp.dir!("interrupt")
    File.ln_s!(Path.join(candidate, "share"), Path.join(wrapper, "share"))
    File.mkdir!(Path.join(wrapper, "bin"))
    launcher = Path.join(wrapper, "bin/ontic")

    File.write!(launcher, """
    #!/bin/sh
    set -e
    if [ "$1" = start ]; then
      cp "$HOME/../lane.json" "$HOME/before-boot.json"
      echo "$$" > "$HOME/listener.pid"
    elif [ "$1" = eval ] && [ -f "$HOME/listener.pid" ]; then
      nc -z 127.0.0.1 "$BROWSER_PORT"
      nc -z 127.0.0.1 "$AGENT_PORT"
      kill -KILL "$PPID"
      exit 0
    fi
    exec "#{candidate}/bin/ontic" "$@"
    """)

    File.chmod!(launcher, 0o700)

    # Redirect inherited descriptors so the orphan cannot hold System.cmd open.
    log = Path.join(wrapper, "stage.log")
    args = [@cli, "stage", id, "--release", wrapper, "--prev-release", current]
    {_, rc} = System.cmd("sh", ["-c", ~S(exec "$@" >"$0" 2>&1), log | args], opts)
    assert rc == 137, File.read!(log)
    {json, 0} = lane(["status", id], opts)
    lease = Jason.decode!(json)
    ports = [lease["browser_port"], lease["agent_port"]]
    stage = Path.join(lease["root"], "stage")
    before_boot = Jason.decode!(File.read!(Path.join(stage, "before-boot.json")))
    assert File.read!(Path.join(stage, "listener.pid")) == "#{lease["pid"]}\n"
    assert before_boot["pid"] == lease["pid"]
    assert before_boot["started"] == lease["started"]
    assert lease["live"]
    refute lease["drift"]
    assert {_, 1} = lane(["down", id], opts)

    for port <- ports do
      assert {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [], 1000)
      :gen_tcp.close(socket)
    end

    assert {_, 0} = lane(["down", id, "--force"], opts)

    for port <- ports do
      assert {:error, :econnrefused} = :gen_tcp.connect({127, 0, 0, 1}, port, [], 1000)
    end

    refute File.exists?(lease["root"])
  end

  defp live(home, current) do
    {services, 0} = System.cmd("launchctl", ["list"])
    [pid] = for [_, pid] <- Regex.scan(~r/^(\d+)\t\S+\t\S+\.ontic$/m, services), do: pid
    config = Path.join(home, ".config/ontic")

    files =
      for file <- [config | Path.wildcard(Path.join(config, "**/*"), match_dot: true)] do
        stat = File.lstat!(file)
        digest = if stat.type == :regular, do: :crypto.hash(:sha256, File.read!(file))
        {file, stat.inode, stat.mode, stat.mtime, stat.size, digest}
      end

    # Live sessions keep writing. Compare stable database identity and grants.
    sql = "SELECT oid, datdba, datacl, datallowconn FROM pg_database WHERE datname = 'ontic_prod'"
    {database, 0} = System.cmd("psql", ["-XAt", "-d", "postgres", "-c", sql])
    refute database == ""
    {File.read_link!(current), pid, files, database}
  end
end
