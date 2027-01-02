defmodule Ontic.Runtime.SessionTest do
  # A session's drain and the records it keeps (Ontic.Runtime.Session).
  # Fake harness.
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  alias Ontic.{Ledger, Repo, Runtime}
  alias Ontic.Agents.Presence
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Workers.Worker

  defp launch!(ref) do
    worktree = Ontic.TestTmp.dir!("session-" <> ref)

    {:ok, id} =
      Runtime.start_session("worker", kind: :worker, ticket_ref: ref, worktree: worktree)

    id
  end

  @tag spec: "ontic.deploy.req.in_app_update"
  test "drain queues prompts and refuses new launches until released", %{seeded: s} do
    dir = Ontic.TestTmp.dir!("drain")
    Ontic.TestEnv.put(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :state, dir))
    {:ok, id} = Runtime.start_session(s.pm)
    pid = Runtime.whereis(id)
    marker = Ontic.Ops.Quiet.drain_file()
    File.touch!(marker)

    assert {:error, {:refused, _}} =
             Runtime.start_session("worker", kind: :worker, ticket_ref: "drain", worktree: dir)

    assert :ok = Runtime.send_message(id, Ecto.UUID.generate(), "hello")
    assert %{core: %{turn_seq: 0, queue: [_]}} = :sys.get_state(pid)
    File.rm!(marker)
    assert eventually(fn -> :sys.get_state(pid).core.turn_seq == 1 end)
  end

  @tag spec: "ontic.platform.host_telemetry"
  test "a live session's harness is known by its process, and gone with it", %{seeded: _s} do
    id = launch!("bw-harness1")
    pid = Runtime.whereis(id)
    assert {id, Runtime.info(id).os_pid} in Runtime.harness_processes()
    assert Ontic.Runtime.Session.running_step(id, 1_000) == nil

    mon = Process.monitor(pid)
    :ok = Runtime.send_system(id, "!exit 1", "test")
    assert_receive {:DOWN, ^mon, :process, ^pid, _}, 5_000
    assert eventually(fn -> not List.keymember?(Runtime.harness_processes(), id, 0) end)
    assert Ontic.Runtime.Session.running_step(id, 1_000) == nil
  end

  @tag spec: "ontic.runtime.session.req.session_records"
  @tag :capture_log
  test "crash stderr tail is persisted secret-screened on sessions.stderr_tail and exposed in Runtime.info",
       %{seeded: s} do
    id = launch!("bw-stderr1")
    pid = Runtime.whereis(id)
    mon = Process.monitor(pid)

    # Simulate stderr chunks arriving on the harness process before an abrupt crash exit.
    info = Runtime.info(id)
    send(pid, {:stderr, info.os_pid, "fatal: harness failed to connect\nline two of stderr\n"})
    _ = :sys.get_state(pid)

    live_info = Runtime.info(id)
    assert live_info.stderr =~ "fatal: harness failed to connect"
    assert is_list(live_info.recent_calls)

    # Trigger an abnormal exit status from FakeHarness.
    :ok = Runtime.send_system(id, "!exit 1", "test")
    assert_receive {:DOWN, ^mon, :process, ^pid, _}, 5_000

    row = Repo.get!(Ontic.Sessions.Session, id)
    assert row.status == :ended
    assert row.end_reason == :crashed
    assert row.stderr_tail =~ "fatal: harness failed to connect"
    assert row.stderr_tail =~ "line two of stderr"
    assert s.pm != nil
  end

  @tag spec: "ontic.runtime.session.req.reliability_launch_and_stderr"
  @tag :capture_log
  test "Runtime.Session fires Codex skills/list timeout timer even with zero stdout", %{
    seeded: s
  } do
    Ontic.TestEnv.put(Ontic.Harness.Codex, skills_wait_ms: 40)
    dir = Ontic.TestTmp.dir!("codex-skills-timer")
    prompt_log = Path.join(dir, "turns.log")
    fake_codex = Path.join(dir, "codex-silent")

    # Minimal silent Codex app-server: answers initialize, thread/start & mcpServerStatus/list,
    # ignores skills/list completely, and logs turn/start to prompt_log when flushed by the timer!
    File.write!(fake_codex, """
    #!/usr/bin/env python3
    import json, sys

    for raw in sys.stdin:
        msg = json.loads(raw)
        method = msg.get("method")
        mid = msg.get("id")
        if method == "initialize":
            print(json.dumps({"id": mid, "result": {"userAgent": "codex/0.174.0"}}), flush=True)
        elif method == "thread/start":
            print(json.dumps({"id": mid, "result": {"thread": {"id": "thr_silent"}}}), flush=True)
        elif method == "mcpServerStatus/list":
            print(json.dumps({"id": mid, "result": {"data": [{"name": "ontic", "runtimeStatus": "connected", "tools": {"ontic_ping": {}}, "resources": [], "resourceTemplates": [], "authStatus": "bearerToken"}]}}), flush=True)
        elif method == "skills/list":
            # Intentionally silent — never replies!
            pass
        elif method == "turn/start":
            with open(#{inspect(prompt_log)}, "a") as f:
                f.write(json.dumps(msg["params"]) + "\\n")
            print(json.dumps({"id": mid, "result": {"turn": {"id": "turn_1"}}}), flush=True)
            print(json.dumps({"method": "turn/completed", "params": {"threadId": "thr_silent", "turn": {"id": "turn_1", "status": "completed"}}}), flush=True)
    """)

    File.chmod!(fake_codex, 0o755)
    fake = Ontic.FakeHarness.setup()
    codex_shim = Path.join(fake.shims, "codex")
    File.rm!(codex_shim)
    File.ln_s!(fake_codex, codex_shim)
    Ontic.TestEnv.put(Ontic.Harness, modules: %{})

    {:ok, id} =
      Runtime.start_session("worker",
        kind: :worker,
        ticket_ref: "bw-codex-timer",
        project: s.triage,
        worktree: dir,
        harness: :codex,
        profile: "work",
        model: "gpt-5.4"
      )

    :ok = Runtime.send_system(id, "/implement bw-codex-timer", "test")

    assert eventually(fn ->
             File.exists?(prompt_log) and File.read!(prompt_log) =~ "/implement bw-codex-timer"
           end)

    :ok = Runtime.end_session(id)
  end

  @tag spec: "ontic.web.shell.req.presence_words"
  test "a thread works while a command its turn left goes on, and is idle once it ends", %{
    seeded: s
  } do
    {:ok, id} = Runtime.start_session(s.pm)
    presence = fn -> Presence.of(Repo.get!(Ontic.Sessions.Session, id)) end
    :ok = Runtime.send_system(id, "!job_started j1 local_bash", "test")
    assert eventually(fn -> match?(%{status: :idle, turn_seq: 1}, Runtime.info(id)) end)
    assert presence.() == :working
    assert Ontic.Ops.Quiet.report().quiet

    # The rows hear of the end, which moves no status.
    :ok = Runtime.send_system(id, "!job_started j2 local_bash\n!job_done j1", "test")
    assert eventually(fn -> match?(%{status: :idle, turn_seq: 2}, Runtime.info(id)) end)
    assert presence.() == :working

    :ok = Phoenix.PubSub.subscribe(Ontic.PubSub, Presence.topic())
    pid = Runtime.whereis(id)
    os_pid = Runtime.info(id).os_pid
    send(pid, {:stdout, os_pid, ~s({"event": "job_done", "job_id": "j2"}\n)})
    assert_receive {:thread_changed, {:chat, _agent}}, 5_000
    assert presence.() == :idle
  end

  @tag spec: "ontic.deploy.req.ship_waits_for_quiet"
  test "a restart waits for a subagent that outlives its turn, and not for a command", %{
    seeded: s
  } do
    {:ok, id} = Runtime.start_session(s.pm)
    :ok = Runtime.send_system(id, "!job_started j1 local_bash", "test")
    assert eventually(fn -> match?(%{status: :idle, turn_seq: 1}, Runtime.info(id)) end)
    assert Ontic.Ops.Quiet.report().quiet

    tell = fn event ->
      pid = Runtime.whereis(id)
      send(pid, {:stdout, Runtime.info(id).os_pid, Jason.encode!(event) <> "\n"})
      :sys.get_state(pid)
    end

    tell.(%{event: "work_started", work_id: "w1", name: "Check the tests", background: true})
    assert %{status: :idle} = Runtime.info(id)
    assert %{quiet: false, waiting_on: ["1 session still busy"]} = Ontic.Ops.Quiet.report()

    # The command still runs.
    tell.(%{event: "work_done", work_id: "w1", status: "completed"})
    assert Presence.own_work?(id)
    assert Ontic.Ops.Quiet.report().quiet
  end

  @tag spec: "ontic.visibility.launch_secrets_unlogged"
  test "the log of a crash names the session, and has nothing of the call it broke on", %{
    seeded: s
  } do
    id = start!(s.pm)
    {pid, down} = monitor!(id)
    held = Ecto.UUID.generate()

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {{:function_clause, _stack}, _call} =
                 catch_exit(GenServer.call(pid, {:no_such_call, held}))
      end)

    assert log =~ "handle_call/3"
    refute log =~ held
    assert log =~ id
    assert_receive {:DOWN, ^down, _, _, _}, 5_000
  end
end
