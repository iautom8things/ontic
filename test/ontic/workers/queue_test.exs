Code.require_file("helpers.exs", __DIR__)

defmodule Ontic.Workers.QueueTest do
  # The cap, the queue and the slot that frees (ontic.workers.cap_queues_extra),
  # and stop on a queued worker (ontic.workers.stop).
  # async: false -- drives the global Workers.Server singleton
  use Ontic.RuntimeCase, async: false

  @moduletag :workers

  import Ontic.WorkersHelpers

  alias Ontic.{Agents, Holds, Pending, Repo, Runtime, Workers}
  alias Ontic.Agents.Icon
  alias Ontic.Runtime.{Asks, Gate}
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Sessions.Session
  alias Ontic.Tools.Tokens
  alias Ontic.Workers.Worker

  @tickets ~w(bw-7q2 bw-9k1 bw-3m8 bw-2x8 bw-5t1 bw-6h3)

  setup %{seeded: s} do
    t = boards!(%{"triage" => [project: "triage", tickets: @tickets]})
    %{session: pm, bearer: bearer} = caller!(s.pm)
    {:ok, t: t, pm: pm, bearer: bearer}
  end

  defp four!(bearer) do
    for ref <- ~w(bw-7q2 bw-9k1 bw-3m8 bw-2x8),
        into: %{} do
      id = start_worker!(bearer, ref)["session_id"]
      {ref, keep_busy!(id)}
    end
  end

  # A queued worker's kickoff reads the ticket from the board store.
  defp hang_ticket!(t, ref) do
    on_exit(&Ontic.Bw.Store.reset!/0)

    Ontic.Bw.Store.put_for_test(%{path: t.boards["triage"], domain: :work, sha: "abc"}, [
      %{"id" => ref, "title" => "Ticket " <> ref, "status" => "open", "description" => "!hang"}
    ])
  end

  defp live?(ref), do: Workers.live_session(ref) != nil

  @tag spec: "ontic.workers.cap_queues_extra"
  @tag spec: "ontic.workers.scenario.fifth_queues"
  @tag spec: "ontic.workers.scenario.fake_pm_reports_queue"
  @tag spec: "ontic.web.shell.req.worker_pick"
  test "the fifth start queues with no worktree and no session, and the PM reports it", %{
    t: t,
    bearer: bearer,
    pm: pm
  } do
    assert Workers.cap() == 8
    cap!(4)

    first_four =
      for ref <- ~w(bw-7q2 bw-9k1 bw-3m8 bw-2x8) do
        answer = start_worker!(bearer, ref)
        keep_busy!(answer["session_id"])
        "#{ref}: #{answer["message"]}"
      end

    assert live_workers() == 4

    assert %{
             "status" => "queued",
             "position" => 1,
             "message" => "All 4 worker slots are busy, so it starts when one frees up."
           } = fifth = start_worker!(bearer, "bw-5t1")

    refute Enum.any?(calls(t.log), &(&1.tool in ["make", "git"] and &1.args =~ "bw-5t1"))
    refute Repo.exists?(from x in Session, where: x.ticket_ref == "bw-5t1")
    assert worker!("bw-5t1").status == :queued

    parent = Icon.mark_for(Ontic.Agents.get("triage-pm"))
    assert is_map(parent)

    for ref <- ~w(bw-7q2 bw-9k1 bw-3m8 bw-2x8 bw-5t1) do
      assert Icon.mark_for(worker!(ref)) == parent
    end

    summary = Enum.join(first_four ++ ["bw-5t1: #{fifth["message"]}"], " ")
    assert {:ok, _} = call!(bearer, "ontology.report", %{"summary" => summary})

    assert [item] =
             Pending.list_open(DateTime.utc_now(), kind: :report)
             |> Enum.filter(&(&1.refs["session_id"] == pm.id))

    assert item.summary =~ "bw-5t1: All 4 worker slots are busy, so it starts when one frees up."
  end

  @tag spec: "ontic.workers.cap_queues_extra"
  @tag spec: "ontic.web.shell.req.worker_pick"
  @tag spec: "ontic.workers.scenario.slot_frees_oldest_starts"
  test "when a worker session ends, the oldest queued worker starts into the slot", %{
    t: t,
    bearer: bearer,
    log: log
  } do
    cap!(4)
    hang_ticket!(t, "bw-5t1")
    workers_supervisor!()
    ids = four!(bearer)
    start_worker!(bearer, "bw-5t1")
    start_worker!(bearer, "bw-6h3")

    follow!(ids["bw-7q2"])
    :ok = Runtime.close(ids["bw-7q2"])
    await_status(ids["bw-7q2"], :ended)
    assert Repo.get!(Session, ids["bw-7q2"]).end_reason == :finished

    # Its kickoff carries the ticket's summary, which keeps this one busy.
    assert eventually(fn ->
             Enum.any?(Ontic.FakeHarness.prompts(log), &(&1["text"] =~ "Ticket summary:\n!hang"))
           end)

    assert worker!("bw-6h3").status == :queued

    assert [%{"position" => 1}] =
             Workers.status("bw-6h3", DateTime.utc_now()) |> Jason.encode!() |> Jason.decode!()

    assert live_workers() == 4
    assert worker!("bw-5t1").worktree =~ "triage-bw-5t1"
    assert Icon.mark_for(worker!("bw-5t1")) == Icon.mark_for(Ontic.Agents.get("triage-pm"))
  end

  @tag spec: "ontic.workers.cap_queues_extra"
  @tag spec: "ontic.runtime.floor.gate_hot_path"
  @tag spec: "ontic.runtime.floor.ask_settles_on_end"
  test "a killed worker frees its slot and loses its gate state and last action", %{
    bearer: bearer
  } do
    cap!(4)
    workers_supervisor!()

    for ref <- ~w(bw-9k1 bw-3m8 bw-2x8) do
      keep_busy!(start_worker!(bearer, ref)["session_id"])
    end

    id = follow_idle!(start_worker!(bearer, "bw-7q2")["session_id"])
    {pid, monitor} = monitor!(id)
    assert Runtime.lookup({:worker, "bw-7q2"}) == id
    hold = ask_hold!(Repo.get!(Session, id), 51)
    {:ok, token} = Tokens.issue(id)

    # Kill a running tool without interrupting the turn's final sandbox writes.
    :ok = Runtime.send_system(id, "!tool Bash mix test\n!hang", "test")
    await_event(id, {:tool_started, %{name: "Bash", summary: "mix test"}})
    _ = :sys.get_state(pid)
    assert eventually(fn -> Ontic.Workers.Server.last_actions()["bw-7q2"] end)
    start_worker!(bearer, "bw-5t1")
    assert worker!("bw-5t1").status == :queued
    assert Rows.get(id).pid == pid
    :ok = Rows.checked!(id, "a-tool", :allow)
    :ok = Rows.allow_session!(id, "a-command")

    Process.exit(pid, :kill)

    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    await_status(id, :ended)
    assert Repo.get!(Session, id).end_reason == :crashed
    assert %{status: :withdrawn, result: receipt} = Repo.reload!(hold)
    assert receipt == Asks.receipt()
    assert %{status: :settled, receipt: ^receipt, offers: []} = hold_item(hold)
    assert :error = Tokens.session_for(token)
    assert eventually(fn -> live?("bw-5t1") and is_nil(Rows.get(id)) end)
    refute Map.has_key?(Ontic.Workers.Server.last_actions(), "bw-7q2")
    refute Rows.checked?(id, "a-tool")
    refute Rows.session_allowed?(id, "a-command")
  end

  @tag spec: "ontic.workers.cap_queues_extra"
  @tag spec: "ontic.workers.scenario.queue_survives_restart"
  test "the queue keeps its order across a restart of the Workers supervisor", %{
    t: t,
    bearer: bearer
  } do
    cap!(4)
    hang_ticket!(t, "bw-5t1")
    workers_supervisor!()
    ids = four!(bearer)
    start_worker!(bearer, "bw-5t1")
    start_worker!(bearer, "bw-6h3")

    # Server restarts after the task supervisor it starts the queue on.
    assert {:ok,
            {%{strategy: :rest_for_one},
             [%{start: {Task.Supervisor, :start_link, _}}, %{id: Ontic.Workers.Server}]}} =
             Ontic.Workers.Supervisor.init([])

    # Let promotion release the shared sandbox connection before stopping its supervisor.
    await_worker_tasks()
    :ok = stop_supervised(Ontic.Workers.Supervisor)
    start_supervised!(Ontic.Workers.Supervisor.child_spec([]))
    _ = :sys.get_state(Ontic.Workers.Server)

    assert Repo.all(
             from w in Worker,
               where: w.status == :queued,
               order_by: [asc: w.queued_at],
               select: w.ticket_ref
           ) == ["bw-5t1", "bw-6h3"]

    follow!(ids["bw-9k1"])
    :ok = Runtime.end_session(ids["bw-9k1"])
    await_status(ids["bw-9k1"], :ended)

    assert eventually(fn -> live?("bw-5t1") end)
    refute live?("bw-6h3")
    await_worker_tasks()
  end

  defp await_worker_tasks do
    _ = :sys.get_state(Ontic.Workers.Server)

    for pid <- Task.Supervisor.children(Ontic.Workers.Tasks) do
      ref = Process.monitor(pid)

      assert_receive {:DOWN, ^ref, :process, ^pid, reason} when reason in [:normal, :noproc],
                     5_000
    end
  end

  @tag spec: "ontic.workers.stop"
  @tag spec: "ontic.workers.scenario.stop_queued"
  test "stop takes a queued worker out of the queue and starts nothing for an ended one", %{
    t: t,
    bearer: bearer,
    log: harness_log
  } do
    cap!(1)
    %{"session_id" => id} = start_worker!(bearer, "bw-3m8")
    follow_idle!(id)
    :ok = Runtime.close(id)
    await_status(id, :ended)

    keep_busy!(start_worker!(bearer, "bw-9k1")["session_id"])
    assert %{"status" => "queued"} = start_worker!(bearer, "bw-5t1")
    starts = length(Ontic.FakeHarness.starts(harness_log))
    assert starts == 2
    clear!(t.log)

    assert {:ok, %{"status" => "stopped"}} =
             call!(bearer, "workers.stop", %{"ticket_ref" => "bw-5t1"})

    assert worker!("bw-5t1").status == :dequeued
    refute Repo.exists?(from x in Session, where: x.ticket_ref == "bw-5t1")
    assert calls(t.log, "git") == []

    assert {:ok, %{"status" => "dismissed"}} =
             call!(bearer, "workers.stop", %{"ticket_ref" => "bw-3m8"})

    assert worker!("bw-3m8").status == :started
    assert Runtime.lookup({:worker, "bw-3m8"}) == nil
    assert length(Ontic.FakeHarness.starts(harness_log)) == starts
  end

  @tag spec: "ontic.workers.stop"
  @tag spec: "ontic.visibility.agent_text_screened"
  @tag :capture_log
  test "a screen cut short twice changes no worker, and each call says to try again", %{
    bearer: bearer
  } do
    cap!(1)
    keep_busy!(start_worker!(bearer, "bw-9k1")["session_id"])
    assert %{"status" => "queued"} = start_worker!(bearer, "bw-5t1")

    Ontic.ToolsHelpers.unfinished_secrets()

    for {tool, ref} <- [
          {"workers.stop", "bw-5t1"},
          {"workers.stop", "bw-9k1"},
          {"workers.start", "bw-6h3"}
        ] do
      assert {:tool_error, text} = call!(bearer, tool, %{"ticket_ref" => ref})
      assert text =~ "the secret screen did not finish, twice"
    end

    assert worker!("bw-5t1").status == :queued
    assert live?("bw-9k1")
    refute Repo.get_by(Worker, ticket_ref: "bw-6h3")
  end

  @tag spec: "ontic.workers.cap_queues_extra"
  @tag spec: "ontic.workers.track_from_own_events"
  test "a worker session a hold's approval relaunches moves the track and frees its slot", %{
    t: t,
    bearer: bearer
  } do
    cap!(1)
    workers_supervisor!()
    first = follow_idle!(start_worker!(bearer, "bw-9k1")["session_id"])

    # Workers run free, which holds nothing; the hold comes from ask-me.
    assert {:hold, text} =
             Gate.check(%{Rows.get(first) | mode: :ask}, %{
               tool: "Bash",
               command: "rm -rf /srv/elsewhere",
               cwd: worker!("bw-9k1").worktree,
               tool_use_id: nil
             })

    [_, ref] = Regex.run(~r/hold (h-\d+)\./, text)
    :ok = Runtime.close(first)
    await_status(first, :ended)

    # The approval reaches no live session, so it relaunches the worker.
    {:ok, _} = Holds.approve(:owner, Holds.get(ref))
    assert eventually(fn -> live?("bw-9k1") end)
    second = follow!(Workers.live_session("bw-9k1").id)
    refute second == first
    await_status(second, :idle)

    checks = Path.join(t.root, "checks.jsonl")

    File.write!(
      checks,
      Jason.encode!(%{
        event: "tool_started",
        call_id: "c1",
        name: "Bash",
        summary: "mix precommit"
      })
    )

    :ok = Runtime.send_system(second, "!replay " <> checks, "test")
    await_event(second, {:turn_started, _})
    await_status(second, :idle)
    _ = :sys.get_state(Ontic.Workers.Server)
    assert worker!("bw-9k1").stage == :checks

    keep_busy!(second)
    assert %{"status" => "queued"} = start_worker!(bearer, "bw-5t1")

    :ok = Runtime.close(second)
    await_status(second, :ended)
    assert eventually(fn -> live?("bw-5t1") end)
  end

  @tag spec: "ontic.web.shell.req.worker_pick"
  @tag spec: "ontic.web.shell.scn.worker_pick_skips_live"
  test "workers do not reserve agent marks" do
    agents = Agents.list()
    scout = Icon.next("scout", agents)

    insert_worker!(
      Map.merge(
        %{ticket_ref: "bw-ev4", board: "triage", repo: "/tmp/triage", status: :starting},
        Icon.to_fields(scout)
      )
    )

    assert Icon.next("scout", agents) == scout
  end

  test "finished :idle workers do not hog the cap and remain wakeable via workers.message", %{
    bearer: bearer,
    log: log
  } do
    cap!(2)

    id1 = follow_idle!(start_worker!(bearer, "bw-7q2")["session_id"])
    id2 = follow_idle!(start_worker!(bearer, "bw-9k1")["session_id"])
    assert Workers.active_count() == 0

    # Even with cap 2 and 2 idle live workers, a 3rd worker starts immediately without queueing.
    third = start_worker!(bearer, "bw-3m8")
    assert third["status"] in ["starting", "running"]
    refute third["status"] == "queued"
    id3 = follow_idle!(third["session_id"])
    assert is_binary(id3)

    # Idle workers remain wakeable via workers.message.
    assert {:ok, %{"delivery" => "delivered"}} =
             call!(bearer, "workers.message", %{
               "ticket_ref" => "bw-7q2",
               "text" => "Wake up for follow-up"
             })

    assert eventually(fn ->
             Enum.any?(
               Ontic.FakeHarness.prompts(log),
               &(&1["session"] == id1 and &1["text"] =~ "Wake up for follow-up")
             )
           end)

    assert Repo.get!(Session, id2).status == :idle
  end

  # The update marker of a state folder of this test's own.
  defp drain! do
    state = Ontic.TestTmp.dir!("worker-drain")
    put_env(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :state, state))
    File.touch!(Ontic.Ops.Quiet.drain_file())
  end

  @tag spec: "ontic.workers.cap_queues_extra"
  test "a place that frees during an update leaves the queue waiting, and it goes on after", %{
    t: t,
    bearer: bearer
  } do
    cap!(1)
    hang_ticket!(t, "bw-5t1")
    workers_supervisor!()
    id = keep_busy!(start_worker!(bearer, "bw-7q2")["session_id"])
    assert start_worker!(bearer, "bw-5t1")["status"] == "queued"

    drain!()
    :ok = Runtime.end_session(id)
    await_status(id, :ended)
    await_worker_tasks()
    assert %{status: :queued, error: nil} = worker!("bw-5t1")

    # The update did not restart Ontic. The sweep finds the free place.
    File.rm!(Ontic.Ops.Quiet.drain_file())
    put_env(Ontic.Runtime.Recovery, ready: true)
    Ontic.Jobs.ReliabilitySweep.run()
    assert eventually(fn -> live?("bw-5t1") end)
    await_worker_tasks()
  end

  @tag spec: "ontic.workers.cap_queues_extra"
  test "a start that an update overtakes waits in the queue", %{bearer: bearer} do
    drain!()
    assert start_worker!(bearer, "bw-7q2")["status"] == "queued"
    assert %{status: :queued, error: nil} = worker!("bw-7q2")
  end

  # What a stop of Ontic leaves behind when it falls after the session opened
  # and before the first message reached its inbox.
  defp cut_before_kickoff!(t, status) do
    row = worker_session!("adhoc-cut", %{status: :idle, started_at: DateTime.utc_now()})
    path = Ontic.Paths.worker_brief("adhoc-cut")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "!reply Read the whole brief.")

    insert_worker!(%{
      ticket_ref: "adhoc-cut",
      title: "Cut brief",
      mode: :prompt,
      repo: t.boards["triage"],
      domain: :work,
      status: status,
      session_id: if(status == :started, do: row.id),
      session_ids: if(status == :started, do: [row.id], else: [])
    })

    row
  end

  for status <- [:started, :starting] do
    @tag spec: "ontic.workers.scenario.queue_survives_restart"
    test "a #{status} worker that Ontic stopped before its brief went out gets it after boot", %{
      t: t,
      log: log
    } do
      row = cut_before_kickoff!(t, unquote(status))
      Ontic.Runtime.Recovery.run([Repo.reload!(row)], fn _ -> flunk("nothing to go on with") end)
      workers_supervisor!()

      assert eventually(fn ->
               Enum.count(
                 Ontic.FakeHarness.prompts(log),
                 &(&1["text"] =~ "Read the whole brief.")
               ) == 1
             end)

      assert %{status: :started, session_id: id} = worker!("adhoc-cut")
      assert id != row.id
      assert Repo.reload!(row).status == :ended
      await_worker_tasks()
    end
  end
end
