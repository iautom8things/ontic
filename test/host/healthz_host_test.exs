defmodule Ontic.Host.HealthzHostTest do
  # /healthz over real HTTP, read with curl as bin/ontic-ship reads it, while
  # its probes block the ways a live VM can: a probe that traps exits waits
  # on a GenServer.call that never returns, a DNS lookup sits in a suspended
  # inet_gethost, secret-scan and a shim ignore SIGTERM and never exit, and
  # the VM's file server is stuck on a read that never returns. On dc502bd
  # that last one held release/1, and so every answer. The second test makes
  # share/release.json itself a read that never returns.
  use OnticWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Ontic.ToolsHelpers, only: [put_env: 2]

  alias Ontic.Ops.Health

  @moduletag :host
  @timeout 200

  setup do
    dir = Ontic.TestTmp.dir!("healthz-host")
    release = Path.join(dir, "release")
    File.mkdir_p!(Path.join(release, "share"))
    File.write!(Path.join(release, "share/release.json"), ~s({"sha":"8b41d2f"}))

    server =
      start_supervised!(
        {Bandit, plug: OnticWeb.AgentEndpoint, ip: :loopback, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    on_exit(fn ->
      run("/bin/sh", ["-c", ~s[pkill -9 -f "$0/(secret-scan|claude)"; true], dir])
    end)

    {:ok, dir: dir, release: release, url: "http://127.0.0.1:#{port}/healthz"}
  end

  # Commands run through a port on an absolute path, never System.cmd, whose
  # executable lookup goes through the file server these tests jam.
  defp run(executable, args) do
    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: args
      ])

    collect(port, "")
  end

  defp collect(port, out) do
    receive do
      {^port, {:data, data}} -> collect(port, out <> data)
      {^port, {:exit_status, status}} -> {out, status}
    after
      15_000 -> flunk("a command ran past 15 s: #{out}")
    end
  end

  defp healthz(url) do
    started = System.monotonic_time(:millisecond)
    {out, 0} = run("/usr/bin/curl", ["-sS", "-m", "10", "-w", "\n%{http_code}", url])
    elapsed = System.monotonic_time(:millisecond) - started
    [body, code] = String.split(out, ~r/\n(?=\d{3}$)/)
    {elapsed, String.to_integer(code), Jason.decode!(body)}
  end

  defp hanging!(dir, name) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\ntrap '' TERM INT HUP PIPE\nwhile :; do sleep 1; done\n")
    File.chmod!(path, 0o755)
    path
  end

  # A FIFO no process writes: opening it to read waits for a writer. The
  # unblock opens it read-write, so it never waits for a reader of its own.
  defp fifo!(dir, name) do
    path = Path.join(dir, name)
    {_out, 0} = run("/usr/bin/mkfifo", [path])
    on_exit(fn -> run("/bin/sh", ["-c", ~s(printf '{}' 1<>"$0"), path]) end)
    path
  end

  defp warnings(log), do: log |> String.split("\n") |> Enum.filter(&(&1 =~ "[warning] /healthz"))

  @tag spec: "ontic.deploy.req.healthz_fields"
  @tag spec: "ontic.deploy.req.healthz_verdict"
  @tag spec: "ontic.deploy.scn.stuck_field_answers_on_time"
  test "with every probe blocked and the file server stuck, each answer arrives on time",
       %{dir: dir, release: release, url: url} do
    stuck = start_supervised!({Agent, fn -> :ok end})
    :ok = :sys.suspend(stuck)

    # Its own task traps exits too, so a kill reaches the probe and nothing else.
    trapping_call = fn ->
      Process.flag(:trap_exit, true)

      fn ->
        Process.flag(:trap_exit, true)
        GenServer.call(stuck, :never, :infinity)
      end
      |> Task.async()
      |> Task.await(:infinity)
    end

    put_env(:req_options, [])

    put_env(Health,
      timeout: @timeout,
      release_root: release,
      look_cache: trapping_call,
      secret_scan: hanging!(dir, "secret-scan"),
      shims: [hanging!(dir, "claude")],
      mcpd_url: "http://ontic-healthz-host.invalid:7499/healthz"
    )

    {:ok, _hostent} = :inet.gethostbyname(~c"localhost")
    gethost = Process.whereis(:inet_gethost_native)
    :ok = :sys.suspend(gethost)
    on_exit(fn -> :sys.resume(gethost) end)

    # Holds the file server, and every File call queued behind it.
    jam = fifo!(dir, "jam")
    reader = spawn(fn -> File.read(jam) end)
    on_exit(fn -> Process.exit(reader, :kill) end)

    {polls, log} = with_log(fn -> for _poll <- 1..2, do: healthz(url) end)

    for {elapsed, code, body} <- polls do
      assert elapsed < Health.deadline_ms(timeout: @timeout) + 1_000
      assert code == 503
      assert body["sha"] == "8b41d2f"
      assert body["pid"] == String.to_integer(System.pid())
      assert body["failing"] == ["pending_migrations", "look_cache"]
      assert body["pending_migrations"] == "fail: no answer within 200 ms"
      assert body["look_cache"] == "fail: no answer within 200 ms"
      assert body["mcpd"] == "degraded: no answer within 200 ms"
      assert body["secret_scan"] == "degraded: no answer within 200 ms"
      assert body["shims"] == "degraded: claude does not resolve"
      assert %{"database" => "ok", "oban" => "ok"} = body
    end

    lines = warnings(log)
    assert length(lines) == 8, Enum.join(lines, "\n")

    assert Enum.any?(
             lines,
             &(&1 =~
                 ~r"pending_migrations had no answer within 200 ms; killing it at .*:file\.call/2")
           )

    for field <- ~w(look_cache mcpd secret_scan),
        do: assert(Enum.any?(lines, &(&1 =~ "/healthz #{field} had no answer within 200 ms")))

    refute log =~ "#PID<"
    refute log =~ dir
  end

  @tag spec: "ontic.deploy.req.healthz_fields"
  @tag spec: "ontic.deploy.req.healthz_verdict"
  @tag spec: "ontic.deploy.scn.stuck_report_answers_on_time"
  test "with share/release.json a read that never returns, each answer is a 503 naming health, on time",
       %{dir: dir, url: url} do
    root = Path.join(dir, "stuck")
    File.mkdir_p!(Path.join(root, "share"))
    fifo!(Path.join(root, "share"), "release.json")
    put_env(Health, timeout: @timeout, release_root: root)

    {polls, log} = with_log(fn -> for _poll <- 1..2, do: healthz(url) end)

    for {elapsed, code, body} <- polls do
      assert elapsed < Health.deadline_ms(timeout: @timeout) + 1_000
      assert code == 503

      assert %{"status" => "fail", "failing" => ["health"], "sha" => "unknown"} = body
      assert body["health"] == "fail: the report did not finish within 1700 ms"
      assert body["pid"] == String.to_integer(System.pid())
    end

    assert [line, _second] = warnings(log)
    assert line =~ "/healthz health had no answer within 1700 ms; killing it at "
    assert line =~ "Ontic.Ops.Health.release/1"
    refute log =~ root
  end
end
