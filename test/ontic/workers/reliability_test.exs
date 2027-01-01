Code.require_file("helpers.exs", __DIR__)

defmodule Ontic.Workers.ReliabilityTest do
  # async: false -- drives global Workers.Server singleton and shared ticket_ref state
  use Ontic.RuntimeCase, async: false
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :workers

  import Ontic.WorkersHelpers

  alias Ontic.{Pending, Projects, Repo, Runtime, Threads, ToolsHelpers, Workers}
  alias Ontic.Jobs.WorkerNotify
  alias Ontic.Runtime.{Inbox, Records}
  alias Ontic.Sessions.Session
  alias Ontic.Workers.Server

  setup %{seeded: s} do
    t = boards!(%{"triage" => [project: "triage", tickets: ~w(bw-r1 bw-r2 bw-r3)]})
    %{bearer: bearer, session: pm} = caller!(s.pm)
    workers_supervisor!()
    _ = :sys.get_state(Ontic.Workers.Server)

    on_exit(&tasks_done/0)

    {:ok, t: t, bearer: bearer, pm: pm, s: s}
  end

  # A task that is stopped in the middle of a query takes the test's connection with it.
  defp tasks_done do
    eventually(fn ->
      case Process.whereis(Ontic.Workers.Tasks) do
        nil -> true
        _pid -> Task.Supervisor.children(Ontic.Workers.Tasks) == []
      end
    end)
  end

  defp notices(session_id),
    do: Enum.filter(Inbox.waiting(session_id), &(&1.text =~ "Worker notice:"))

  test "WorkerNotify enqueues durably in :oban mode and delivers via perform_job", %{
    bearer: bearer,
    pm: pm
  } do
    put_env(Workers, notify_mode: :oban)
    answer = start_worker!(bearer, "bw-r1", %{"notify" => true})
    id = follow_idle!(answer["session_id"])

    assert eventually(fn ->
             all_enqueued(worker: WorkerNotify) != []
           end)

    assert notices(pm.id) == []
    [job | _] = all_enqueued(worker: WorkerNotify)
    assert :ok = perform_job(WorkerNotify, job.args)
    assert [%{sender_session_id: ^id, via: "workers.notify"}] = notices(pm.id)
  end

  test "a worker's notice whose starter is archived, with no lead, waits on the owner once", %{
    t: t,
    s: s
  } do
    {:ok, project} =
      Projects.create(:owner, %{
        name: "No lead #{System.unique_integer([:positive])}",
        domain: :work
      })

    {:ok, thread} = Threads.create(s.triage, %{title: "Archived starter"}, by: :owner)
    starter = ToolsHelpers.session!(s.pm, %{thread_id: thread.id, status: :ended})
    {:ok, _} = Threads.archive(thread)
    worker_row = worker_session!("bw-r1", %{status: :ended, end_reason: :finished})

    insert_worker!(%{
      ticket_ref: "bw-r1",
      board: t.boards["triage"],
      repo: t.boards["triage"],
      project_id: project.id,
      status: :started,
      session_id: worker_row.id,
      session_ids: [worker_row.id],
      notify_starter: true,
      started_by_session_id: starter.id,
      started_by_agent_id: s.pm.id
    })

    {:ok, job} = WorkerNotify.enqueue("bw-r1", {:ended, worker_row.id, :finished})
    Oban.drain_queue(queue: :delivery)
    assert %{state: "completed"} = Repo.reload!(job)
    assert :ok = perform_job(WorkerNotify, job.args)

    assert [item] = Pending.open_for(:report, "session_id", worker_row.id)
    assert item.summary =~ "could not be told"

    assert %{kind: :note} =
             Enum.find(Ontic.Attention.state(fleet: false).notes, &(&1.data[:item] == item))
  end

  test "F8b: archived starter thread routes workers.notify to active project lead PM", %{
    t: t,
    s: s
  } do
    {:ok, retired} = Threads.create(s.triage, %{title: "Retired PM thread"}, by: :owner)
    retired_session = ToolsHelpers.session!(s.pm, %{thread_id: retired.id, status: :ended})
    {:ok, _} = Threads.archive(retired)

    live_lead = start!(s.pm)
    worker_row = worker_session!("bw-r1", %{status: :ended, end_reason: :finished})

    insert_worker!(%{
      ticket_ref: "bw-r1",
      board: t.boards["triage"],
      repo: t.boards["triage"],
      project_id: s.triage.id,
      status: :started,
      session_id: worker_row.id,
      session_ids: [worker_row.id],
      notify_starter: true,
      started_by_session_id: retired_session.id,
      started_by_agent_id: s.pm.id
    })

    assert :ok = Workers.notify_starter("bw-r1", {:ended, worker_row.id, :finished})
    # Delivered to active lead PM, not to the archived retired thread.
    assert Repo.exists?(
             from r in Inbox.Row,
               where: r.session_id == ^live_lead and r.via == "workers.notify"
           )

    refute Repo.exists?(
             from r in Inbox.Row,
               where: r.session_id == ^retired_session.id and r.via == "workers.notify"
           )
  end

  test "Workers.Server preserves DB on {:shutdown, _} exit and reconciles Recovery-ended notices",
       %{t: t, pm: pm} do
    # 1. {:shutdown, :stopping} must NOT mark the live worker session :crashed.
    session = worker_session!("bw-r1", %{status: :running})

    insert_worker!(%{
      ticket_ref: "bw-r1",
      board: t.boards["triage"],
      repo: t.boards["triage"],
      status: :started,
      session_id: session.id,
      session_ids: [session.id],
      notify_starter: true,
      started_by_session_id: pm.id
    })

    fake_pid =
      spawn(fn ->
        {:ok, _} = Registry.register(Ontic.Runtime.Registry, {:worker, "bw-r1"}, session.id)
        receive do: (:stop -> exit({:shutdown, :stopping}))
      end)

    assert eventually(fn -> Runtime.lookup({:worker, "bw-r1"}) == session.id end)
    :ok = Server.watch(session.id, "bw-r1")

    ref = Process.monitor(fake_pid)
    send(fake_pid, :stop)
    assert_receive {:DOWN, ^ref, :process, ^fake_pid, {:shutdown, :stopping}}
    _ = :sys.get_state(Server)

    assert Repo.reload!(session).status == :running
    assert is_nil(Repo.reload!(session).end_reason)

    # 2. Simulate Recovery ending the session silently, then Workers.Server booting.
    Records.end_row!(session, :host_restarted, DateTime.utc_now())
    assert tasks_done()
    :ok = stop_supervised(Workers.Supervisor)
    workers_supervisor!()

    assert eventually(fn ->
             Enum.any?(notices(pm.id), &(&1.text =~ "ended (host restarted)"))
           end)
  end

  @tag spec: "ontic.workers.crash_words"
  test "the starter of a crashed worker reads that it crashed, and its last error", %{seeded: s} do
    pm = ToolsHelpers.session!(s.pm, status: :running)
    ended = %{status: :ended, end_reason: :crashed, ended_at: DateTime.utc_now()}

    session =
      worker_session!("bw-r1", Map.put(ended, :stderr_tail, "warning: slow\nout of memory\n"))

    insert_worker!(%{
      ticket_ref: "bw-r1",
      repo: "/tmp/x",
      status: :started,
      session_id: session.id,
      session_ids: [session.id],
      notify_starter: true,
      started_by_session_id: pm.id
    })

    :ok = Workers.notify_starter("bw-r1", {:ended, session.id, :crashed})
    assert [%{text: text}] = notices(pm.id)
    assert text =~ "The bw-r1 worker crashed. Its last error: out of memory"
  end

  @tag spec: "ontic.workers.stopped_answering"
  test "the starter of a worker that Ontic stopped as hung does not read that it finished", %{
    seeded: s
  } do
    pm = ToolsHelpers.session!(s.pm, status: :running)
    session = worker_session!("bw-r1", %{status: :idle})

    insert_worker!(%{
      ticket_ref: "bw-r1",
      repo: "/tmp/x",
      status: :started,
      session_id: session.id,
      session_ids: [session.id],
      notify_starter: true,
      started_by_session_id: pm.id
    })

    turn = fn seq, stop ->
      now = DateTime.utc_now()

      Repo.insert!(%Ontic.Sessions.Turn{
        session_id: session.id,
        seq: seq,
        by: :agent,
        started_at: now,
        ended_at: now,
        stop_reason: stop
      })
    end

    turn.(1, "hung")
    assert [%{state: "idle", stopped_answering: true}] = Workers.status("bw-r1")

    # A second look at the same turn adds nothing.
    for _twice <- 1..2, do: Workers.notify_starter("bw-r1", {:idle, session.id, 1})
    assert [%{text: text}] = notices(pm.id)
    assert text =~ "The bw-r1 worker stopped answering, so Ontic stopped its turn. It is idle."
    refute text =~ "Last action"
    refute text =~ "finished"

    turn.(2, "end_turn")
    :ok = Workers.notify_starter("bw-r1", {:idle, session.id, 2})
    assert List.last(notices(pm.id)).text =~ "finished its turn and is idle."
    refute Map.has_key?(hd(Workers.status("bw-r1")), :stopped_answering)

    turn.(3, "hung")
    action = {"running", "mix test", DateTime.utc_now()}
    :sys.replace_state(Server, &put_in(&1.last["bw-r1"], action))
    :ok = Workers.notify_starter("bw-r1", {:idle, session.id, 3})

    assert List.last(notices(pm.id)).text =~
             "stopped its turn. Last action: running mix test. It is idle."

    # What a linked machine reads.
    snapshot = OnticWeb.Peer.ReadController.build_snapshot(DateTime.utc_now(), :all, :all)
    workers = snapshot |> Jason.encode!() |> Jason.decode!() |> Map.fetch!("workers")

    assert %{"state" => "idle", "stopped_answering" => true, "last_action" => "running mix test"} =
             Enum.find(workers, &(&1["ref"] == "bw-r1"))

    turn.(4, "no_text")
    assert [%{state: "idle", no_answer: true} = silent] = Workers.status("bw-r1")
    refute Map.has_key?(silent, :stopped_answering)

    snapshot = OnticWeb.Peer.ReadController.build_snapshot(DateTime.utc_now(), :all, :all)
    workers = snapshot |> Jason.encode!() |> Jason.decode!() |> Map.fetch!("workers")

    assert %{"state" => "idle", "no_answer" => true} =
             Enum.find(workers, &(&1["ref"] == "bw-r1"))
  end

  @tag spec: "ontic.workers.federated_list"
  test "the list a linked machine reads says why a worker broke, until it is dismissed" do
    ended = %{status: :ended, ended_at: DateTime.utc_now()}

    for {ref, reason} <- [{"bw-r1", :quota}, {"bw-r2", :finished}] do
      session = worker_session!(ref, Map.put(ended, :end_reason, reason))
      ids = %{session_id: session.id, session_ids: [session.id]}
      insert_worker!(Map.merge(ids, %{ticket_ref: ref, repo: "/tmp/x", status: :started}))
    end

    error = String.duplicate("No such branch. ", 40)
    insert_worker!(%{ticket_ref: "bw-r3", repo: "/tmp/x", status: :failed, error: error})

    sent = fn ref ->
      snapshot = OnticWeb.Peer.ReadController.build_snapshot(DateTime.utc_now(), :all, :all)
      workers = snapshot |> Jason.encode!() |> Jason.decode!() |> Map.fetch!("workers")
      Enum.find(workers, &(&1["ref"] == ref))
    end

    assert %{"state" => "ended_early", "end_reason" => "quota"} = sent.("bw-r1")
    refute is_map_key(sent.("bw-r2"), "end_reason")
    assert %{"state" => "failed", "start_error" => short} = sent.("bw-r3")
    assert String.length(short) == 200

    assert {:ok, _answer} = Workers.dismiss(Workers.owner(), "bw-r1")
    assert %{"state" => "stopped"} = dismissed = sent.("bw-r1")
    refute is_map_key(dismissed, "end_reason")
  end

  @tag spec: "ontic.access.req.one_domain_link"
  test "what a personal worker did last does not cross a link for work only" do
    for {ref, domain, object} <- [
          {"bw-r1", :personal, "mix test garden"},
          {"bw-r2", :work, "mix test invoices"}
        ] do
      session = worker_session!(ref, %{status: :idle, domain: domain})

      insert_worker!(%{
        ticket_ref: ref,
        repo: "/tmp/x",
        domain: domain,
        status: :started,
        session_id: session.id,
        session_ids: [session.id]
      })

      action = {"running", object, DateTime.utc_now()}
      :sys.replace_state(Server, &put_in(&1.last[ref], action))
    end

    sent = fn key ->
      DateTime.utc_now()
      |> OnticWeb.Peer.ReadController.build_snapshot(:all, key)
      |> Jason.encode!()
    end

    assert sent.(:all) =~ "mix test garden"
    assert sent.(:work) =~ "mix test invoices"
    refute sent.(:work) =~ "garden"
    refute sent.(:work) =~ "bw-r1"
  end

  @tag spec: "ontic.worktrees.put_away"
  test "F2: Workers.message wakes a Recovery-idle worker, and its worktree comes back first", %{
    t: t,
    bearer: bearer,
    log: log
  } do
    answer = start_worker!(bearer, "bw-r1")
    id = follow_idle!(answer["session_id"])

    # Simulate Recovery leaving an idle DB row with no live GenServer process.
    pid = Runtime.whereis(id)
    mon = Process.monitor(pid)
    :ok = DynamicSupervisor.terminate_child(Ontic.Runtime.SessionSupervisor, pid)
    assert_receive {:DOWN, ^mon, :process, ^pid, _}
    assert is_nil(Runtime.whereis(id))
    assert Repo.get!(Session, id).status == :idle

    worktree = worker!("bw-r1").worktree
    File.rm_rf!(worktree)

    assert {:ok, %{"delivery" => "delivered"}} =
             call!(bearer, "workers.message", %{
               "ticket_ref" => "bw-r1",
               "text" => "Continue after restart"
             })

    assert eventually(fn ->
             Enum.any?(
               Ontic.FakeHarness.prompts(log),
               &(&1["text"] =~ "Continue after restart")
             )
           end)

    assert Ontic.Worktrees.registered(t.boards["triage"], "bw-r1") == worktree
  end

  @tag :capture_log
  test "reserves :starting row before Worktrees.ensure and cancels cleanly on workers.stop", %{
    t: t,
    bearer: bearer
  } do
    ready_file = Path.join(t.root, "git-ready")
    wait_file = Path.join(t.root, "git-go")

    fake_env!([
      {"FAKE_GIT_READY_FILE", ready_file},
      {"FAKE_GIT_WAIT_FILE", wait_file}
    ])

    put_env(Workers, Keyword.put(Ontic.Env.get(Workers, []), :sync_start_wait_ms, 50))

    # Returns immediately as "starting" once sync wait expires, with :starting row reserved & counted!
    answer = start_worker!(bearer, "bw-r1")
    assert answer["status"] == "starting"
    assert eventually(fn -> File.exists?(ready_file) end)
    assert worker!("bw-r1").status == :starting
    assert Workers.active_count() >= 1

    # Stopping while :starting cancels worktree setup gracefully (no orphan :starting row).
    assert {:ok, %{"status" => "stopped"}} =
             call!(bearer, "workers.stop", %{"ticket_ref" => "bw-r1"})

    File.touch!(wait_file)
    assert eventually(fn -> not Workers.starter_live?("bw-r1") end)
    assert worker!("bw-r1").status == :dequeued
    assert Workers.active_count() == 0
  end

  @tag :capture_log
  test "async handoff notifies starter on both :ok (started) and {:error, ...} (failed)", %{
    t: t,
    bearer: bearer,
    pm: pm
  } do
    ready_ok = Path.join(t.root, "ok-ready")
    wait_ok = Path.join(t.root, "ok-go")

    fake_env!([
      {"FAKE_GIT_READY_FILE", ready_ok},
      {"FAKE_GIT_WAIT_FILE", wait_ok}
    ])

    put_env(Workers, Keyword.put(Ontic.Env.get(Workers, []), :sync_start_wait_ms, 40))

    assert %{"status" => "starting"} = start_worker!(bearer, "bw-r1")
    assert eventually(fn -> File.exists?(ready_ok) end)
    File.touch!(wait_ok)

    assert eventually(fn ->
             Enum.any?(notices(pm.id), &(&1.text =~ "bw-r1" and &1.text =~ "finished setting up"))
           end)

    # Now verify async failure also sends a Worker notice.
    ready_fail = Path.join(t.root, "fail-ready")
    wait_fail = Path.join(t.root, "fail-go")

    fake_env!([
      {"FAKE_GIT_READY_FILE", ready_fail},
      {"FAKE_GIT_WAIT_FILE", wait_fail},
      {"FAKE_GIT_EXIT", "128"},
      {"FAKE_GIT_SAYS", "fatal: No space left on device"}
    ])

    assert %{"status" => "starting"} = start_worker!(bearer, "bw-r2")
    assert eventually(fn -> File.exists?(ready_fail) end)
    File.touch!(wait_fail)

    assert eventually(fn ->
             Enum.any?(notices(pm.id), &(&1.text =~ "bw-r2" and &1.text =~ "did not start"))
           end)

    assert worker!("bw-r2").status == :failed
    assert worker!("bw-r2").setup_log =~ "No space left"
  end

  test "a harness that is not installed is named, with the machine and a way out", %{
    bearer: bearer
  } do
    launch = Ontic.Env.get(Ontic.Runtime.Launch, [])
    put_env(Ontic.Runtime.Launch, Keyword.delete(launch, :grok))

    assert {:tool_error, message} =
             call!(bearer, "workers.start", %{"ticket_ref" => "bw-r1", "harness" => "grok"})

    assert message =~ "Grok does not run on #{Ontic.Instances.name()}."
    assert message =~ "pick another harness"
    refute message =~ "no_executable"
  end

  test "launch_error surfaces actionable reason when worktree is already busy", %{
    t: t,
    bearer: bearer,
    s: s
  } do
    # Pre-create the worktree path and occupy it with another live session.
    wt_path = Path.join(t.root, "triage-bw-r3")
    File.mkdir_p!(wt_path)
    repo = t.boards["triage"]
    name = Path.basename(wt_path)
    File.mkdir_p!(Path.join([repo, ".git", "worktrees", name]))
    File.write!(Path.join([repo, ".git", "worktrees", name, "HEAD"]), "ref: refs/heads/bw-r3\n")
    File.write!(Path.join([repo, ".git", "worktrees", name, "gitdir"]), "#{wt_path}/.git\n")
    File.write!(Path.join(wt_path, ".git"), "gitdir: #{repo}/.git/worktrees/#{name}\n")

    other_id =
      start!(s.worker,
        kind: :worker,
        ticket_ref: "bw-other-occupant",
        project: s.triage,
        worktree: wt_path
      )

    assert is_binary(other_id)

    assert {:tool_error, message} = call!(bearer, "workers.start", %{"ticket_ref" => "bw-r3"})
    assert message =~ "Another live session"
    assert message =~ "bw-other-occupant"
    assert message =~ wt_path
    refute message =~ "Ontic could not start"
  end
end
