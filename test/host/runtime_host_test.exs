defmodule Ontic.Host.RuntimeHostTest do
  # The session runtime's process rules on homebox, against the fake harness
  # under erlexec with no model call: large lines, the line cap, a harness
  # that ignores cancel, the reaper, and a SIGKILLed node followed by
  # Recovery on a fresh node.
  use Ontic.RuntimeCase, async: false

  import ExUnit.CaptureLog

  alias Ontic.{Agents, FakeHarness, Repo, Runtime}
  alias Ontic.Runtime.Reaper
  alias Ontic.Runtime.Session, as: SessionProcess
  alias Ontic.Sessions.Session

  @moduletag :host
  @moduletag timeout: 180_000

  @macos :os.type() == {:unix, :darwin}

  defp alive_in_group?(pgid) do
    {out, 0} = System.cmd("ps", ["-A", "-o", "pgid="])
    out |> String.split() |> Enum.member?(to_string(pgid))
  end

  # Whether any process the OS shows the environment of carries
  # ONTIC_SESSION=id. The scan's output never leaves this function.
  defp tagged_alive?(id) do
    {out, _} = System.cmd("ps", ["-A", "-ww", "-E", "-o", "pid=,command="])
    String.contains?(out, "ONTIC_SESSION=" <> id)
  end

  @tag spec: "ontic.runtime.session.req.line_cap"
  @tag spec: "ontic.runtime.session.scenario.two_mb_line_whole"
  @tag spec: "ontic.runtime.session.scenario.line_over_cap"
  test "a 2 MB line arrives whole, and a line past the cap ends the session as error and kills the group",
       %{seeded: s, log: log} do
    id = start!(s.pm)
    say!(id, "m-1", "!big 2000000")
    %{event: {:notice, %{text: text}}} = await_event(id, {:notice, _})
    await_status(id, :idle)

    [%{"bytes" => bytes, "sha256" => sha}] = FakeHarness.entries(log, "big")
    assert text == "big #{bytes} #{sha}"
    assert bytes == 2_000_000
    refute_received {:session, ^id, {:event, %{event: {:notice, _}}}}
    assert Runtime.info(id).status == :idle
    :ok = Runtime.end_session(id)

    over_id = start!(s.pm, line_cap: 1_000_000)
    say!(over_id, "m-1", "!raw 2000000")
    await_status(over_id, :ended)

    assert Repo.get!(Session, over_id).end_reason == :error
    over_start = List.last(FakeHarness.starts(log))
    assert eventually(fn -> not alive_in_group?(over_start["pgid"]) end)
  end

  @tag spec: "ontic.runtime.session.req.hang_timer"
  @tag spec: "ontic.runtime.session.req.end_cleanup"
  @tag spec: "ontic.runtime.session.scenario.hung_harness_ignores_cancel"
  test "a harness that ignores cancel ends as hung after the cancel wait", %{seeded: s, log: log} do
    id = start!(s.pm, limits: %{hang_ms: 2_000, cancel_wait_ms: 1_000})
    assert eventually(fn -> FakeHarness.starts(log) != [] end)

    say!(id, "m-1", "!ignore_cancel\n!hang")
    assert eventually(fn -> match?([%{"value" => true}], FakeHarness.entries(log, "cancel")) end)
    await_status(id, :ended, 10_000)

    assert Repo.get!(Session, id).end_reason == :hung
    [start] = FakeHarness.starts(log)
    assert eventually(fn -> not alive_in_group?(start["pgid"]) end)
  end

  @tag spec: "ontic.runtime.session.req.hang_timer"
  test "a silent turn goes on while a command it started runs, and stops at its limit",
       %{seeded: s, log: log} do
    limits = %{hang_ms: 4_000, work_look_ms: 3_000, work_hang_ms: 7_000}
    id = start!(s.pm, limits: limits)
    {pid, _ref} = monitor!(id)

    say!(id, "m-1", "!setsid_child\n!hang")
    turn = fn -> :sys.get_state(pid).core.turn end
    assert eventually(fn -> match?(%{silent_ms: 7_000}, turn.()) end, 10_000)
    assert FakeHarness.entries(log, "cancel") == []

    await_status(id, :idle, 15_000)
    assert Ontic.Runtime.Records.last_turn(id).stop_reason == "hung"
    note = :sys.get_state(pid).core.context
    assert note =~ "These commands you started may still run: "
    :ok = Runtime.end_session(id)
  end

  @tag spec: "ontic.runtime.session.req.idle_holds"
  @tag spec: "ontic.runtime.session.req.end_cleanup"
  @tag spec: "ontic.runtime.session.scenario.reaper_catches_escaped_child"
  test "a setsid child holds idle while alive, and ending the session reaps it and logs it", %{
    seeded: s,
    log: log
  } do
    id = start!(s.pm, limits: %{idle_ms: 3_600_000, idle_recheck_ms: 3_600_000})
    {pid, _ref} = monitor!(id)
    say!(id, "m-1", "!setsid_child")
    await_status(id, :idle)

    [%{"pid" => child}] = FakeHarness.entries(log, "child")
    state = :sys.get_state(pid)
    assert SessionProcess.still_busy?(state)

    assert Enum.any?(
             Reaper.leftovers(state.session.id, state.launch.cwd, state.os_pid),
             &(&1.pid == child)
           )

    token = state.core.timers[:idle]
    send(pid, {:timer, :idle, token})
    assert eventually(fn -> :sys.get_state(pid).core.timers[:idle] != token end, 15_000)
    assert :sys.get_state(pid).core.status == :idle
    assert os_alive?(child)

    {_res, captured} = with_log(fn -> :ok = Runtime.end_session(id) end)

    assert Repo.get!(Session, id).end_reason == :ended_by_owner
    assert eventually(fn -> not os_alive?(child) end)
    assert captured =~ "reaped pid #{child}"
    assert captured =~ "sleep"
    refute tagged_alive?(id)
  end

  @tag spec: "ontic.runtime.session.req.end_cleanup"
  test "a hidden child in a checkout ends with its session, and what may be somebody else's stays",
       %{seeded: s, log: log} do
    tree = Ontic.TestTmp.dir!("hidden-tree")
    id = start!(s.pm)

    # Started by nobody the session knows, in the same folder.
    start = "(/bin/sleep 600 >/dev/null 2>&1 & echo $!)"
    {out, 0} = System.cmd("sh", ["-c", start], cd: tree, env: [{"ONTIC_SESSION", nil}])
    foreign = out |> String.trim() |> String.to_integer()

    say!(id, "m-1", "!hidden_child child #{tree}\n!hidden_child loose #{tree}")
    await_status(id, :idle)
    assert eventually(fn -> length(FakeHarness.entries(log, "child")) == 2 end)
    children = Map.new(FakeHarness.entries(log, "child"), &{&1["hidden"], &1["pid"]})
    %{"child" => child, "loose" => loose} = children

    on_exit(fn ->
      pids = Enum.map([foreign, child, loose], &to_string/1)
      System.cmd("kill", ["-9" | pids], stderr_to_stdout: true)
    end)

    assert Enum.all?([foreign, child, loose], &os_alive?/1)
    {_res, captured} = with_log(fn -> :ok = Runtime.end_session(id) end)

    assert eventually(fn -> not os_alive?(child) end)

    assert captured =~
             "reaped pid #{child} (#{if @macos, do: "/bin/"}sleep) left by session #{id}"

    # The loose one let go of the harness before, so it looks like the foreign one.
    assert os_alive?(loose)
    assert os_alive?(foreign)
  end

  @tag spec: "ontic.runtime.session.req.end_cleanup"
  test "in a thread's own folder a hidden child ends, and on a Mac the owner's detached program lives",
       %{seeded: s, log: log} do
    {:ok, thread} = Ontic.Threads.create(s.triage, %{})
    id = start!(s.pm, thread_id: thread.id)
    cwd = Repo.get!(Session, id).cwd
    assert Reaper.managed_cwd?(cwd)

    # As from a shell of the owner that has closed since.
    start = "(/bin/sleep 600 >/dev/null 2>&1 & echo $!)"
    {out, 0} = System.cmd("sh", ["-c", start], cd: cwd, env: [{"ONTIC_SESSION", nil}])
    detached = out |> String.trim() |> String.to_integer()

    say!(id, "m-1", "!hidden_child child #{cwd}")
    await_status(id, :idle)
    assert eventually(fn -> length(FakeHarness.entries(log, "child")) == 1 end)
    [%{"pid" => child}] = FakeHarness.entries(log, "child")

    on_exit(fn ->
      pids = Enum.map([detached, child], &to_string/1)
      System.cmd("kill", ["-9" | pids], stderr_to_stdout: true)
    end)

    assert os_alive?(detached) and os_alive?(child)
    {_res, captured} = with_log(fn -> :ok = Runtime.end_session(id) end)

    assert eventually(fn -> not os_alive?(child) end)

    assert captured =~
             "reaped pid #{child} (#{if @macos, do: "/bin/"}sleep) left by session #{id}"

    if @macos do
      assert os_alive?(detached)
      assert captured =~ "Ontic left pid #{detached}"
    end
  end

  @tag spec: "ontic.runtime.session.req.leftovers_dry_run"
  @tag spec: "ontic.runtime.session.req.end_cleanup"
  test "the reaper matches by environment and by an orphan's managed cwd, and spares unmanaged repos and the rest" do
    id = Ecto.UUID.generate()
    cwd = Ontic.Paths.workdir("reap-#{id}")
    File.mkdir_p!(cwd)
    unmanaged = Ontic.TestTmp.dir!("reap-unmanaged")
    python = "import time; time.sleep(120)"

    spawn_orphan = fn dir, cmd, env ->
      # The subshell exits at once, so the command's parent becomes pid 1.
      {out, 0} =
        System.cmd("sh", ["-c", "(#{cmd} >/dev/null 2>&1 & echo $!) "], cd: dir, env: env)

      String.to_integer(String.trim(out))
    end

    tagged = spawn_orphan.(cwd, "/usr/bin/python3 -c '#{python}'", [{"ONTIC_SESSION", id}])
    sip_orphan = spawn_orphan.(cwd, "/bin/sleep 120", [])
    unmanaged_orphan = spawn_orphan.(unmanaged, "/bin/sleep 120", [])

    other =
      spawn_orphan.(
        cwd,
        "/usr/bin/python3 -c '#{python}'",
        [{"ONTIC_SESSION", Ecto.UUID.generate()}]
      )

    # A child of a live parent in the same cwd, as the owner's shell would run.
    shell = Port.open({:spawn_executable, "/bin/sleep"}, [:binary, args: ["120"], cd: cwd])
    {:os_pid, sheltered} = Port.info(shell, :os_pid)

    on_exit(fn ->
      System.cmd(
        "kill",
        ["-9" | Enum.map([sip_orphan, other, sheltered, unmanaged_orphan], &to_string/1)],
        stderr_to_stdout: true
      )

      File.rm_rf(cwd)
    end)

    assert eventually(fn ->
             Enum.all?([tagged, sip_orphan, other, unmanaged_orphan], &os_alive?/1)
           end)

    {leftovers, captured} = with_log(fn -> Reaper.leftovers(id, cwd, nil) end)
    assert Enum.any?(leftovers, &(&1.pid == tagged))
    assert os_alive?(tagged)
    refute captured =~ "reaped pid"

    # While another session works in the folder, nobody can tell whose the orphan is.
    {found, captured} = with_log(fn -> Reaper.reap(id, cwd) end)
    assert Enum.map(found, & &1.pid) == [tagged]
    assert captured =~ "Ontic left pid #{sip_orphan} "
    assert eventually(fn -> not os_alive?(tagged) end)
    assert Enum.all?([sip_orphan, other, sheltered], &os_alive?/1)

    System.cmd("kill", ["-9", to_string(other)])
    assert eventually(fn -> not os_alive?(other) end)

    # macOS has no mark that tells it from a program the owner started there and detached.
    ended = if @macos, do: [], else: [sip_orphan]
    assert Enum.map(Reaper.reap(id, cwd), & &1.pid) == ended
    assert eventually(fn -> os_alive?(sip_orphan) == @macos end)
    assert os_alive?(sheltered)

    # Unmanaged user repo cwd never lsof-reaps unrelated ppid==1 orphans on macOS or Linux.
    assert Reaper.reap(id, unmanaged) == []
    assert os_alive?(unmanaged_orphan)
  end

  @tag spec: "ontic.runtime.session.req.end_cleanup"
  test "cleanup in a thread's worktree ends the session's server and leaves the owner's running",
       %{seeded: s} do
    tree = Ontic.TestTmp.dir!("shared-tree")
    {:ok, thread} = Ontic.Threads.create(s.triage, %{})
    thread |> Ecto.Changeset.change(worktree: tree) |> Repo.update!()

    File.write!(Path.join(tree, "server.py"), """
    import os, socket, time
    os.setsid()
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    s.listen()
    time.sleep(120)
    """)

    # The subshell exits at once, so neither server has a parent or a terminal.
    server = fn env ->
      start = "(python3 server.py >/dev/null 2>&1 & echo $!)"
      {out, 0} = System.cmd("sh", ["-c", start], cd: tree, env: env)
      out |> String.trim() |> String.to_integer()
    end

    theirs = server.([{"ONTIC_SESSION", nil}])
    on_exit(fn -> System.cmd("kill", ["-9", to_string(theirs)], stderr_to_stdout: true) end)

    id = Ecto.UUID.generate()
    own = server.([{"ONTIC_SESSION", id}])
    assert eventually(fn -> os_alive?(theirs) and os_alive?(own) end)

    assert Enum.map(Reaper.leftovers(id, tree, nil), & &1.pid) == [own]
    assert Enum.map(Reaper.reap(id, tree), & &1.pid) == [own]
    assert eventually(fn -> not os_alive?(own) end)
    assert os_alive?(theirs)
  end

  @tag spec: "ontic.helpers.own_workdir"
  @tag spec: "ontic.runtime.session.req.project_threads"
  @tag spec: "ontic.runtime.session.req.end_cleanup"
  test "on Linux ending a helper or thread session reaps only its own orphan, and siblings go on",
       %{seeded: s} do
    pm = start!(s.pm)
    helper = Agents.get("helper")
    helper_a = start!(helper, kind: :helper, project: s.triage, parent_session_id: pm)
    {:ok, thread} = Ontic.Threads.create(s.triage, %{})
    thread_a = start!(s.pm, thread_id: thread.id)

    orphan_in = fn id ->
      cwd = Repo.get!(Session, id).cwd
      {out, 0} = System.cmd("sh", ["-c", "(/bin/sleep 120 >/dev/null 2>&1 & echo $!)"], cd: cwd)
      String.to_integer(String.trim(out))
    end

    [in_pm, in_helper, in_thread] = Enum.map([pm, helper_a, thread_a], orphan_in)

    on_exit(fn ->
      pids = Enum.map([in_pm, in_helper, in_thread], &to_string/1)
      System.cmd("kill", ["-9" | pids], stderr_to_stdout: true)
    end)

    assert eventually(fn -> Enum.all?([in_pm, in_helper, in_thread], &os_alive?/1) end)

    {h_pid, h_ref} = monitor!(helper_a)
    :ok = Runtime.end_session(helper_a)
    assert_receive {:DOWN, ^h_ref, :process, ^h_pid, _}, 20_000

    assert eventually(fn -> os_alive?(in_helper) == @macos end)
    assert os_alive?(in_pm)
    assert os_alive?(in_thread)
    assert Runtime.whereis(pm) && Runtime.whereis(thread_a)

    {t_pid, t_ref} = monitor!(thread_a)
    :ok = Runtime.end_session(thread_a)
    assert_receive {:DOWN, ^t_ref, :process, ^t_pid, _}, 20_000

    assert eventually(fn -> os_alive?(in_thread) == @macos end)
    assert os_alive?(in_pm)
    assert Runtime.whereis(pm)
  end

  describe "a SIGKILLed node" do
    setup do
      db = "ontic_c1_host_#{System.unique_integer([:positive])}"
      config = Application.fetch_env!(:ontic, Repo)
      base = config |> Keyword.drop([:pool, :pool_size, :name, :database])

      {:ok, admin} = Postgrex.start_link(Keyword.put(base, :database, "postgres"))
      Postgrex.query!(admin, ~s(CREATE DATABASE "#{db}"), [])

      on_exit(fn ->
        {:ok, conn} = Postgrex.start_link(Keyword.put(base, :database, "postgres"))
        Postgrex.query!(conn, ~s[DROP DATABASE "#{db}" WITH (FORCE)], [])
      end)

      repo =
        start_supervised!(
          {Repo, name: nil, database: db, pool: DBConnection.ConnectionPool, pool_size: 2}
        )

      Repo.put_dynamic_repo(repo)
      [_ | _] = Ecto.Migrator.run(Repo, :up, all: true, dynamic_repo: repo, log: false)
      Ontic.Ontology.Seeds.run!()
      pm = Agents.get("triage-pm")
      Repo.put_dynamic_repo(Repo)

      %{db: db, repo: repo, base: base, pm: pm}
    end

    # A node running the app on the scratch database, connected over stdio.
    defp peer!(ctx, background?) do
      paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
      {:ok, peer, _node} = :peer.start(%{connection: :standard_io, args: paths})

      repo =
        Keyword.merge(Application.fetch_env!(:ontic, Repo),
          database: ctx.db,
          pool: DBConnection.ConnectionPool,
          pool_size: 5
        )

      env =
        for app <- [:ontic, :swoosh, :phoenix, :phoenix_live_view, :bcrypt_elixir] do
          {app, Application.get_all_env(app)}
        end

      env =
        env
        |> update_in([:ontic], &Keyword.delete(&1, Ontic.Settings.Resolve))
        |> put_in([:ontic, Repo], repo)
        |> put_in([:ontic, :start_background], background?)

      {:ok, _} = :peer.call(peer, :application, :ensure_all_started, [:elixir])

      for {app, _} <- env, do: :peer.call(peer, Application, :load, [app])
      :ok = :peer.call(peer, Application, :put_all_env, [env])
      {:ok, _} = :peer.call(peer, Application, :ensure_all_started, [:ontic], 60_000)
      peer
    end

    @tag spec: "ontic.runtime.session.req.beam_kill_leaves_nothing"
    @tag spec: "ontic.runtime.session.scenario.sigkill_node"
    @tag spec: "ontic.runtime.session.req.recovery"
    @tag fake_opts: [fake: [resumable: false]]
    test "no harness or tagged child survives the node and the Recovery after it",
         %{log: log} = ctx do
      node = peer!(ctx, false)
      {:ok, id} = :peer.call(node, Runtime, :start_session, [ctx.pm.id, []], 30_000)

      :ok =
        :peer.call(node, Runtime, :send_message, [id, "m-1", "!group_child\n!setsid_child\n!hang"])

      assert eventually(fn -> length(FakeHarness.entries(log, "child")) == 2 end)

      [start] = FakeHarness.starts(log)
      [in_group, escaped] = FakeHarness.entries(log, "child") |> Enum.sort_by(& &1["setsid"])
      beam = :peer.call(node, :os, :getpid, []) |> to_string()
      {_, 0} = System.cmd("kill", ["-9", beam])

      assert eventually(fn -> not alive_in_group?(start["pgid"]) end)
      refute os_alive?(start["pid"])
      refute os_alive?(in_group["pid"])
      assert os_alive?(escaped["pid"]), "the setsid child should outlive the group until Recovery"

      fresh = peer!(ctx, true)

      try do
        assert eventually(fn -> not os_alive?(escaped["pid"]) end, 15_000)

        assert eventually(fn ->
                 :peer.call(fresh, Repo, :get!, [Session, id]).status == :ended
               end)

        assert :peer.call(fresh, Repo, :get!, [Session, id]).end_reason == :host_restarted
        refute tagged_alive?(id)
      after
        :peer.stop(fresh)
      end
    end
  end
end
