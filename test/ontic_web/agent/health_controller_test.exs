defmodule OnticWeb.Agent.HealthControllerTest do
  # GET /healthz on the agent endpoint and the report behind it. The probes
  # run for real: shims and secret-scan are scripts in a tmp dir, and mcpd
  # answers through Req.Test. A test lifts Phoenix.Logger's level for the
  # whole VM, so the module runs apart from the async tests.
  # async: false -- mutates Look.Cache, Logger level, and Ops.Health caches
  use OnticWeb.ConnCase, async: false

  @moduletag :web_platform

  import ExUnit.CaptureLog
  import Ontic.ToolsHelpers, only: [put_env: 2]

  alias Ontic.Ops.Health
  alias Ontic.Repo

  setup do
    dir = Ontic.TestTmp.dir!("healthz")
    release = Path.join(dir, "release")
    File.mkdir_p!(Path.join(release, "share"))
    write_release(release, %{sha: "8b41d2f"})
    {:ok, dir: dir, release: release}
  end

  defp write_release(root, release),
    do: File.write!(Path.join(root, "share/release.json"), Jason.encode!(release))

  # A shim that prints its binary under AGENT_SHIM_RESOLVE=1 and marks a
  # harness start otherwise.
  defp shim(dir, name) do
    path = Path.join(dir, name)
    started = Path.join(dir, "#{name}.started")

    File.write!(path, """
    #!/bin/sh
    if [ "$AGENT_SHIM_RESOLVE" = 1 ]; then echo /opt/fake/bin/#{name}; exit 0; fi
    touch #{started}
    exit 1
    """)

    File.chmod!(path, 0o755)
    {path, started}
  end

  defp script(dir, name, status) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\nexit #{status}\n")
    File.chmod!(path, 0o755)
    path
  end

  defp hanging(dir, name) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\nexec sleep 5\n")
    File.chmod!(path, 0o755)
    path
  end

  # A FIFO no process writes: opening it to read waits for a writer, so the
  # read never returns until unblock/1 opens it to write.
  defp fifo!(dir, name) do
    File.mkdir_p!(dir)
    path = Path.join(dir, name)
    {_out, 0} = System.cmd("mkfifo", [path])
    on_exit(fn -> unblock(path) end)
    path
  end

  # Opened read-write, so it never waits for a reader of its own.
  defp unblock(fifo), do: System.cmd("sh", ["-c", ~s(printf '{}' 1<>"$0"), fifo])

  @tag spec: [
         "ontic.deploy.req.healthz_fields",
         "ontic.deploy.req.ops_routes_agent_endpoint_only",
         "ontic.outbox.bearer_never_printed"
       ]
  test "the agent endpoint answers GET /healthz with every field and no bearer", %{dir: dir} do
    key = Ecto.UUID.generate()
    opts = [dir: dir]
    put_env(Ontic.Mcpd, opts)
    File.write!(Ontic.Mcpd.Keys.key_path(opts), key)
    {:ok, auth} = Ontic.Mcpd.Keys.beam_auth(opts)
    {:ok, bearer} = Ontic.Mcpd.Keys.bearer(opts)

    conn = OnticWeb.AgentEndpoint.call(build_conn(:get, "/healthz"), [])

    body = json_response(conn, 200)

    for credential <- [key, auth, bearer], do: refute(conn.resp_body =~ credential)

    for field <-
          ~w(sha pid database pending_migrations oban look_cache shims secret_scan mcpd protocol_canary acceptance_running file_server) do
      assert Map.has_key?(body, field), field
    end

    assert body["pid"] == String.to_integer(System.pid())
    assert body["recovery_ready"] == false
    assert %{"status" => "ok", "failing" => [], "database" => "ok", "oban" => "ok"} = body
    assert body["protocol_canary"] == "not installed"
    assert body["acceptance_running"] == "not installed"
    assert body["file_server"] == "not installed"
  end

  @tag spec: ["ontic.deploy.req.controller", "ontic.deploy.req.verify_from_launchd_pid"]
  test "the agent endpoint reports readiness after the supervised Recovery task succeeds" do
    on_exit(fn -> :persistent_term.erase({Ontic.Runtime.Recovery, :ready}) end)
    pid = start_supervised!(Ontic.Runtime.Recovery)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 15_000

    conn = OnticWeb.AgentEndpoint.call(build_conn(:get, "/healthz"), [])
    assert %{"recovery_ready" => true} = json_response(conn, 200)
  end

  @tag spec: "ontic.deploy.req.healthz_verdict"
  test "the controller answers 503 when a gating field fails" do
    [[version] | _] = Repo.query!("SELECT version FROM schema_migrations ORDER BY version").rows
    Repo.query!("DELETE FROM schema_migrations WHERE version = $1", [version], write: true)

    body = build_conn() |> OnticWeb.HealthController.show(%{}) |> json_response(503)

    assert body["failing"] == ["pending_migrations"]
    assert body["pending_migrations"] == "fail: #{version} not run"
    assert body["status"] == "fail"
  end

  @tag spec: ["ontic.deploy.req.healthz_fields", "ontic.deploy.req.healthz_verdict"]
  test "with every probe passing, the report is 200 and later stages read not installed",
       %{dir: dir, release: release} do
    {claude, claude_started} = shim(dir, "claude")
    {codex, codex_started} = shim(dir, "codex")
    Req.Test.stub(Ontic.Req, &Plug.Conn.send_resp(&1, 200, "ok"))

    {200, body} =
      Health.report(
        release_root: release,
        shims: [claude, codex],
        secret_scan: script(dir, "secret-scan", 0),
        mcpd_url: "http://mcpd.test/healthz"
      )

    assert %{
             status: "ok",
             failing: [],
             sha: "8b41d2f",
             database: "ok",
             pending_migrations: "ok",
             oban: "ok",
             look_cache: "not installed",
             shims: "ok",
             secret_scan: "ok",
             mcpd: "ok",
             protocol_canary: "not installed",
             acceptance_running: "not installed"
           } = body

    refute File.exists?(claude_started)
    refute File.exists?(codex_started)
  end

  @tag spec: "ontic.deploy.req.healthz_verdict"
  @tag :capture_log
  test "hanging outside probes share one deadline, read degraded and keep the 200",
       %{dir: dir, release: release} do
    Req.Test.stub(Ontic.Req, fn conn ->
      receive do
      after
        5_000 -> Plug.Conn.send_resp(conn, 200, "ok")
      end
    end)

    {elapsed, {200, body}} =
      :timer.tc(
        fn ->
          Health.report(
            release_root: release,
            timeout: 200,
            shims: [hanging(dir, "claude")],
            secret_scan: hanging(dir, "secret-scan"),
            mcpd_url: "http://mcpd.test/healthz"
          )
        end,
        :millisecond
      )

    # Awaited one after another, these three took about 2600 ms.
    assert elapsed < Health.deadline_ms(timeout: 200) + 600
    assert body.shims == "degraded: claude does not resolve"
    assert body.secret_scan == "degraded: no answer within 200 ms"
    assert body.mcpd == "degraded: no answer within 200 ms"
    assert body.failing == []
  end

  @tag spec: [
         "ontic.deploy.req.healthz_fields",
         "ontic.deploy.req.healthz_verdict",
         "ontic.deploy.scn.canary_field_cached"
       ]
  test "protocol_canary shows the cached probe, degraded at worst, and answering starts no claude",
       %{dir: dir} do
    on_exit(fn -> :persistent_term.erase({Ontic.Canary, :claude}) end)
    {claude, claude_started} = shim(dir, "claude")
    at = DateTime.add(DateTime.utc_now(), -300, :second)

    Ontic.Canary.store(%{
      harness: :claude,
      status: :match,
      version: "2.1.337",
      differences: [],
      at: at
    })

    for _poll <- 1..30 do
      assert {200, %{protocol_canary: "ok"}} =
               Health.report(protocol_canary: :auto, shims: [claude])
    end

    Ontic.Canary.store(%{
      harness: :claude,
      status: :drift,
      version: "2.1.341",
      differences: ["mcp_status lacks mcpServers"],
      at: at
    })

    assert {200, %{protocol_canary: "degraded: mcp_status lacks mcpServers", failing: []}} =
             Health.report(protocol_canary: :auto)

    refute File.exists?(claude_started)
  end

  @tag spec: [
         "ontic.deploy.req.healthz_fields",
         "ontic.deploy.req.healthz_verdict",
         "ontic.deploy.scn.stuck_field_answers_on_time"
       ]
  test "a field stuck behind a process that never answers fails on time, and /healthz still answers" do
    stuck = start_supervised!({Agent, fn -> true end})
    :ok = :sys.suspend(stuck)
    put_env(Health, timeout: 200, look_cache: fn -> Agent.get(stuck, & &1) end)

    {{elapsed, conn}, log} =
      with_log(fn ->
        :timer.tc(
          fn -> OnticWeb.AgentEndpoint.call(build_conn(:get, "/healthz"), []) end,
          :millisecond
        )
      end)

    assert elapsed < Health.deadline_ms(timeout: 200) + 500
    body = json_response(conn, 503)
    assert body["look_cache"] == "fail: no answer within 200 ms"
    assert body["failing"] == ["look_cache"]
    assert %{"database" => "ok", "oban" => "ok", "pending_migrations" => "ok"} = body

    # One warning names the field and where it was stuck, with no argument:
    # the stuck Agent's pid is an argument of every call in that stack.
    assert [line] = String.split(log, "\n") |> Enum.filter(&(&1 =~ "/healthz"))
    assert line =~ "[warning]"

    assert line =~
             "/healthz look_cache had no answer within 200 ms; killing it at :gen.do_call/4 <"

    assert line =~ "Ontic.Ops.Health.look_cache/1"
    refute line =~ inspect(stuck)
  end

  @tag spec: [
         "ontic.deploy.req.healthz_fields",
         "ontic.deploy.req.healthz_verdict",
         "ontic.deploy.scn.stuck_report_answers_on_time"
       ]
  test "a report stuck outside every field answers 503 naming health on time, and logs where",
       %{dir: dir} do
    root = Path.join(dir, "stuck")
    fifo!(Path.join(root, "share"), "release.json")
    put_env(Health, timeout: 200, release_root: root)

    {{elapsed, conn}, log} =
      with_log(fn ->
        :timer.tc(
          fn -> OnticWeb.AgentEndpoint.call(build_conn(:get, "/healthz"), []) end,
          :millisecond
        )
      end)

    assert elapsed < Health.deadline_ms(timeout: 200) + 1_000
    body = json_response(conn, 503)

    assert %{"status" => "fail", "failing" => ["health"], "sha" => "unknown"} = body
    assert body["health"] == "fail: the report did not finish within 1700 ms"
    assert body["pid"] == String.to_integer(System.pid())

    assert [line] = String.split(log, "\n") |> Enum.filter(&(&1 =~ "/healthz"))
    assert line =~ "[warning]"
    assert line =~ "/healthz health had no answer within 1700 ms; killing it at "
    assert line =~ "Ontic.Ops.Health.release/1"
    refute line =~ root
  end

  @tag spec: [
         "ontic.deploy.req.healthz_fields",
         "ontic.deploy.req.healthz_reports_acceptance",
         "ontic.deploy.scn.stuck_field_answers_on_time"
       ]
  test "with the database out of reach, acceptance_running reads degraded and /healthz answers on time" do
    put_env(Health, timeout: 200, acceptance_running: :auto)

    # Another process holds the test's one connection for reads, so every
    # query waits for a connection that does not come.
    test = self()

    holder =
      Task.async(fn ->
        Repo.transaction(
          fn ->
            send(test, :holding)
            receive do: (:release -> :ok)
          end,
          write: false
        )
      end)

    assert_receive :holding

    {elapsed, conn} =
      :timer.tc(
        fn -> OnticWeb.AgentEndpoint.call(build_conn(:get, "/healthz"), []) end,
        :millisecond
      )

    send(holder.pid, :release)
    Task.await(holder)

    assert elapsed < Health.deadline_ms(timeout: 200) + 500
    body = json_response(conn, 503)
    assert body["acceptance_running"] =~ "degraded: "
    assert body["database"] =~ "fail: "
    assert "database" in body["failing"]
    refute "acceptance_running" in body["failing"]
  end
end
