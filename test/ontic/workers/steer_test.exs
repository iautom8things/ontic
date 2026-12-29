Code.require_file("helpers.exs", __DIR__)

defmodule Ontic.Workers.SteerTest do
  # workers.status, workers.stop and workers.message from the PM over /mcp
  # (ontic.workers.status_from_records, .stop, .message).
  # async: false -- contends on shared worker ticket_ref unique index
  use Ontic.RuntimeCase, async: false

  @moduletag :workers

  import Ontic.WorkersHelpers

  alias Ontic.{FakeHarness, Repo, Runtime, Tools}
  alias Ontic.Ledger.Change
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.Session

  setup %{seeded: s} do
    t = boards!(%{"triage" => [project: "triage", tickets: ~w(bw-9k1 bw-7q2 bw-3m8 bw-5t1)]})
    %{session: pm, bearer: bearer} = caller!(s.pm)
    {:ok, t: t, pm: pm, bearer: bearer}
  end

  defp started!(bearer, ref) do
    id = start_worker!(bearer, ref)["session_id"]
    follow_idle!(id)
    id
  end

  defp inbox(id), do: Repo.aggregate(from(r in Inbox.Row, where: r.session_id == ^id), :count)

  @tag spec: "ontic.workers.status_from_records"
  @tag spec: "ontic.workers.scenario.status_is_a_read"
  test "status reads the records and session state, twice the same, and writes nothing", %{
    seeded: s,
    t: t,
    pm: pm,
    log: log
  } do
    running =
      worker_session!("bw-9k1", %{
        harness: :codex,
        model: "gpt-5.5-codex",
        project_id: s.triage.id
      })

    waiting = worker_session!("bw-7q2", %{project_id: s.triage.id})
    hold = ask_hold!(waiting, 31)

    ended =
      worker_session!("bw-3m8", %{
        status: :ended,
        end_reason: :finished,
        ended_at: DateTime.utc_now(),
        project_id: s.triage.id
      })

    base = %{board: t.boards["triage"], repo: t.boards["triage"], project_id: s.triage.id}

    insert_worker!(
      Map.merge(base, %{
        ticket_ref: "bw-9k1",
        status: :started,
        session_id: running.id,
        stage: :checks
      })
    )

    insert_worker!(
      Map.merge(base, %{
        ticket_ref: "bw-7q2",
        status: :started,
        session_id: waiting.id,
        stage: :working
      })
    )

    insert_worker!(
      Map.merge(base, %{
        ticket_ref: "bw-3m8",
        status: :started,
        session_id: ended.id,
        stage: :merged,
        pr_number: 2141,
        merged_at: DateTime.utc_now()
      })
    )

    insert_worker!(
      Map.merge(base, %{ticket_ref: "bw-5t1", status: :queued, queued_at: DateTime.utc_now()})
    )

    now = DateTime.add(hold.inserted_at, 20, :minute)
    ctx = Ontic.ToolsHelpers.ctx(pm, now)
    counts = fn -> {count(Change), count(Session), count(Ontic.Workers.Worker)} end
    before = counts.()

    {:ok, first} = Tools.call(ctx, "workers.status", %{})
    {:ok, second} = Tools.call(ctx, "workers.status", %{})
    assert first == second
    assert Enum.sort(Enum.map(first.workers, & &1.ticket)) == ~w(bw-5t1 bw-7q2 bw-9k1)
    assert %{count: 1, newest: [line]} = first.ended
    assert line =~ "bw-3m8: "
    assert line =~ "(ended, finished, PR 2141)"

    all = Ontic.Workers.status(nil, now)
    assert {:ok, %{workers: limited}} = Tools.call(ctx, "workers.status", %{"limit" => 2})
    assert limited == Enum.take(all, 2)

    for invalid <- [nil, "bad", 2.5] do
      assert Ontic.Workers.status(nil, now, limit: invalid) == all
    end

    by = Map.new(all, &{&1.ticket, &1})
    assert %{state: "running", harness: "Codex", stage: :checks} = by["bw-9k1"]
    assert %{state: "waiting on you", holds: [%{ref: "h-31", minutes: 20}]} = by["bw-7q2"]

    assert %{state: "ended", end_reason: :finished, stage: :merged, pr: 2141} = by["bw-3m8"]
    assert %{state: "queued", position: 1} = by["bw-5t1"]
    refute Jason.encode!(first) =~ ~r/Done|Finished/

    assert counts.() == before

    assert Enum.map(Ontic.Tools.Workers.tools(), & &1.name) ==
             ~w(workers.start workers.status workers.read workers.stop workers.message workers.propose)

    assert FakeHarness.starts(log) == []
    assert calls(t.log, "gh") == []
  end

  @tag spec: "ontic.workers.stop"
  @tag spec: "ontic.workers.message"
  @tag spec: "ontic.workers.scenario.pm_stops_running_worker"
  @tag spec: "ontic.workers.scenario.message_not_running"
  test "the PM stops a worker mid-turn, an ended one refuses a message and a queued one keeps it",
       %{
         t: t,
         bearer: bearer,
         seeded: s
       } do
    id = started!(bearer, "bw-9k1")

    {:ok, %{"delivery" => "delivered"}} =
      call!(bearer, "workers.message", %{"ticket_ref" => "bw-9k1", "text" => "!hang"})

    await_status(id, :running)
    {pid, ref} = monitor!(id)

    assert {:ok, %{"status" => "ended"}} =
             call!(bearer, "workers.stop", %{"ticket_ref" => "bw-9k1"})

    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    assert Repo.get!(Session, id).status == :ended
    assert Runtime.lookup({:worker, "bw-9k1"}) == nil
    assert File.dir?(Path.join(t.root, "triage-bw-9k1"))
    refute Enum.any?(calls(t.log), &(&1.args =~ ~r/worktree remove|branch -[dD]/))

    change = Repo.one!(from c in Change, where: c.reason == "Stopped the worker on bw-9k1")
    assert {change.actor_kind, change.actor_id} == {:agent, s.pm.id}
    assert worker!("bw-9k1").stopped_by_agent_id == s.pm.id

    cap!(0)
    assert %{"status" => "queued"} = start_worker!(bearer, "bw-5t1")
    rows = count(Inbox.Row)

    status = &call!(bearer, "workers.message", %{"ticket_ref" => &1, "text" => "Status?"})
    assert {:tool_error, "bw-9k1 is not running."} = status.("bw-9k1")
    assert {:ok, %{"delivery" => "waits"}} = status.("bw-5t1")

    assert count(Inbox.Row) == rows
  end

  @tag spec: "ontic.workers.message"
  @tag spec: "ontic.workers.scenario.message_between_turns"
  @tag spec: "ontic.workers.scenario.message_mid_turn"
  test "a message between turns starts a turn at once; one mid-turn waits for the turn to end", %{
    bearer: bearer,
    log: log
  } do
    id = started!(bearer, "bw-9k1")
    rows = inbox(id)
    assert [%{"text" => kickoff}] = Enum.filter(FakeHarness.prompts(log), &(&1["session"] == id))
    assert kickoff =~ "[Ontic: kickoff]"

    assert {:ok, %{"delivery" => "delivered"}} =
             call!(bearer, "workers.message", %{
               "ticket_ref" => "bw-9k1",
               "text" => "Rebase on main first."
             })

    assert inbox(id) == rows + 1
    await_event(id, {:turn_started, _})

    assert eventually(fn ->
             matches = List.last(FakeHarness.prompts(log))["text"]

             matches =~
               ~r/\A\[Ontic: Triage PM, session [a-f0-9-]+, sent this with workers\.message\. Not from Owner\.\]\n\nRebase on main first\.\z/
           end)

    await_status(id, :idle)

    call!(bearer, "workers.message", %{"ticket_ref" => "bw-9k1", "text" => "!hang"})
    await_status(id, :running)

    assert eventually(fn ->
             String.ends_with?(List.last(FakeHarness.prompts(log))["text"], "\n\n!hang")
           end)

    prompts = FakeHarness.prompts(log)

    assert {:ok, %{"delivery" => "queued"}} =
             call!(bearer, "workers.message", %{
               "ticket_ref" => "bw-9k1",
               "text" => "Skip the flaky test."
             })

    _ = :sys.get_state(Runtime.whereis(id))
    before_stop = FakeHarness.prompts(log)
    refute Enum.any?(before_stop, &String.ends_with?(&1["text"], "Skip the flaky test."))
    assert before_stop == prompts

    :ok = Runtime.stop_turn(id)
    await_event(id, {:turn_done, %{stop: :cancelled}})

    assert eventually(fn ->
             String.ends_with?(
               List.last(FakeHarness.prompts(log))["text"],
               "\n\nSkip the flaky test."
             )
           end)
  end

  @tag spec: "ontic.workers.status_from_records"
  test "status says how long a live worker is silent, the call it is in and its last words",
       %{bearer: bearer, pm: pm} do
    Ontic.ToolsHelpers.use_secrets(impl: Ontic.FoundSecrets)
    id = started!(bearer, "bw-9k1")
    long = String.duplicate("word ", 60)
    :ok = Runtime.send_system(id, "!reply #{long}token ghp_ and the end.", "test")
    await_status(id, :idle)

    at = fn minutes ->
      Ontic.ToolsHelpers.ctx(pm, DateTime.add(DateTime.utc_now(), minutes, :minute))
    end

    assert {:ok, %{workers: [idle]}} = Tools.call(at.(7), "workers.status", %{})
    assert %{state: "idle", started_at: %DateTime{}, silent_minutes: 7} = idle
    assert idle.last_words =~ ~r/\A….*token \[redacted\] and the end\.\z/
    assert String.length(idle.last_words) == 201
    refute Map.has_key?(idle, :in_call)

    :ok = Runtime.send_system(id, "!tool Bash sleep 900\n!hang", "test")

    assert eventually(fn ->
             match?(
               {:ok, %{workers: [%{in_call: %{name: "Bash", minutes: 3}, turn_minutes: 3}]}},
               Tools.call(at.(3), "workers.status", %{})
             )
           end)

    # A work session reads no output of a personal one.
    session = Repo.get!(Session, id)
    hidden = Ontic.Workers.Signs.of(%{session | domain: :personal}, DateTime.utc_now(), true)
    assert Enum.sort(Map.keys(hidden)) == [:silent_minutes, :started_at]
  end

  @tag spec: "ontic.workers.reliability_and_read"
  @tag :capture_log
  test "workers.read inspects live tool calls, prose, and stderr; preserves crashed/failed diagnostics and enforces domain scope",
       %{bearer: bearer, seeded: s, t: t} do
    # Companion grant: granting workers.status grants workers.read automatically.
    assert Tools.grants?(["workers.status"], "workers.read")
    refute Tools.grants?(["workers.start"], "workers.read")

    id = started!(bearer, "bw-9k1")
    pid = Runtime.whereis(id)
    info = Runtime.info(id)

    # Emit a live tool call + prose + stderr without needing any transcript flush.
    :ok =
      Runtime.send_system(
        id,
        "!tool Bash mix test test/foo_test.exs\n!reply All assertions passed.",
        "test"
      )

    await_status(id, :idle)
    send(pid, {:stderr, info.os_pid, "warning: docker socket slow\n"})
    _ = :sys.get_state(pid)

    assert {:ok, live_read} =
             call!(bearer, "workers.read", %{"ticket_ref" => "bw-9k1", "lines" => 20})

    assert live_read["ticket"] == "bw-9k1"
    assert live_read["session_id"] == id
    assert live_read["live"] == true
    assert live_read["state"] == "idle"
    assert live_read["prose_tail"] =~ "All assertions passed."
    assert live_read["stderr_tail"] =~ "warning: docker socket slow"
    assert Enum.any?(live_read["tool_calls"], &(&1["name"] == "Bash"))
    assert Enum.any?(live_read["events"], &(&1["kind"] == "tool_started"))

    # Crash the worker and verify both workers.read and workers.status preserve "crashed" + stderr_tail.
    mon = Process.monitor(pid)
    :ok = Runtime.send_system(id, "!exit 1", "test")
    assert_receive {:DOWN, ^mon, :process, ^pid, _}, 5_000

    assert {:ok, crashed_read} = call!(bearer, "workers.read", %{"ticket_ref" => "bw-9k1"})
    assert crashed_read["live"] == false
    assert crashed_read["state"] == "crashed"
    assert crashed_read["end_reason"] == "crashed"
    assert crashed_read["stderr_tail"] =~ "warning: docker socket slow"
    assert Ontic.Workers.last_error(Repo.get!(Session, id)) =~ "warning: docker socket slow"

    assert {:ok, %{"workers" => [status_row]}} =
             call!(bearer, "workers.status", %{"ticket_ref" => "bw-9k1"})

    assert status_row["session_id"] == id
    assert status_row["state"] == "crashed"
    assert status_row["end_reason"] == "crashed"
    assert status_row["stderr_tail"] =~ "warning: docker socket slow"

    # Ended-early workers (quota/login_expired) preserve "ended_early" in workers.status instead of flattening to "ended".
    early_session =
      worker_session!("bw-3m8", %{
        status: :ended,
        end_reason: :quota,
        ended_at: DateTime.utc_now(),
        project_id: s.triage.id
      })

    insert_worker!(%{
      ticket_ref: "bw-3m8",
      board: t.boards["triage"],
      repo: t.boards["triage"],
      project_id: s.triage.id,
      status: :started,
      session_id: early_session.id,
      stage: :working,
      setup_log: "mix deps.get failed: no route to host"
    })

    assert {:ok, %{"workers" => [early_row]}} =
             call!(bearer, "workers.status", %{"ticket_ref" => "bw-3m8"})

    assert early_row["state"] == "ended_early"
    assert early_row["setup_log"] =~ "mix deps.get failed"

    # Failed-to-start worker exposes setup_log via workers.read.
    insert_worker!(%{
      ticket_ref: "bw-7q2",
      board: t.boards["triage"],
      repo: t.boards["triage"],
      project_id: s.triage.id,
      status: :failed,
      error: "Setting up the worktree failed.",
      setup_log: "fatal: Error 2"
    })

    assert {:ok, failed_read} = call!(bearer, "workers.read", %{"ticket_ref" => "bw-7q2"})
    assert failed_read["state"] == "failed to start"
    assert failed_read["error"] == "Setting up the worktree failed."
    assert failed_read["setup_log"] =~ "Error 2"

    # Work-profile PM cannot read a personal worker.
    insert_worker!(%{
      ticket_ref: "priv-read-1",
      board: t.boards["triage"],
      repo: t.boards["triage"],
      domain: :personal,
      status: :failed,
      setup_log: "personal secret log"
    })

    assert {:tool_error, "priv-read-1 has no worker."} =
             call!(bearer, "workers.read", %{"ticket_ref" => "priv-read-1"})
  end
end
