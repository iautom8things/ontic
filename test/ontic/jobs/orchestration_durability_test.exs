defmodule Ontic.Jobs.OrchestrationDurabilityTest do
  use Ontic.RuntimeCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :workers

  import Ecto.Query, only: [from: 2]

  alias Ontic.{
    Agents,
    FakeHarness,
    FleetStub,
    Helpers,
    Holds,
    Paths,
    PrWatcher,
    Projects,
    Repo,
    Threads,
    Tools,
    ToolsHelpers
  }

  alias Ontic.Bw.Store
  alias Ontic.Fleet.{Outbox, RemoteNotify}

  alias Ontic.Jobs.{
    HelperDeliver,
    HoldDeliveryReconcile,
    PeerOutboxDrain,
    PmHandoffSweep,
    PromiseWake,
    PrWatchPoll,
    ReliabilitySweep,
    WorkerNotify
  }

  alias Ontic.Runtime.{Inbox, Records}
  alias Ontic.Sessions.Session
  alias Ontic.Workers.{Commitment, Handoffs, Promise}

  defmodule SecretRedactor do
    @behaviour Ontic.Secrets

    @impl Ontic.Secrets
    def screen(text, _opts) do
      case :binary.match(text, "sk-council-leak") do
        {start, length} -> {:found, [%{kind: "token", start: start, length: length}]}
        :nomatch -> :clean
      end
    end
  end

  setup do
    put_env(Ontic.Watches, ready: true)
    :ok
  end

  @tag spec: "ontic.helpers.council_one_message"
  test "council answers persist secret-screened in sessions.council_answer_text and survive watcher loss without Registry RAM",
       %{seeded: s, log: log} do
    put_env(Ontic.Secrets, impl: SecretRedactor)
    pm = start!(s.pm)
    await_event(pm, {:session_started, _})
    template = Agents.get("helper")
    cid = Ecto.UUID.generate()

    seat = fn pos ->
      Records.create!(%{
        agent_id: template.id,
        agent_version_id: Agents.current_version(template).id,
        kind: :helper,
        harness: :claude,
        model: "opus",
        profile: "work",
        domain: :work,
        project_id: s.triage.id,
        cwd: Paths.workdir("triage"),
        parent_session_id: pm,
        started_at: DateTime.utc_now(),
        council_id: cid,
        council_topic: "durability review",
        council_position: pos,
        council_outcome: :running
      })
    end

    seat_a = seat.(0)
    seat_b = seat.(1)

    # Seat A settles with a secret in its text; no Registry entry exists (simulating watcher crash/restart).
    assert :ok =
             Helpers.finish_council_member(
               cid,
               seat_a.id,
               {:answered, "Keep sk-council-leak out of logs. Use Oban."}
             )

    reloaded_a = Repo.get!(Session, seat_a.id)
    assert reloaded_a.council_outcome == :answered
    assert reloaded_a.council_answer_text == "Keep [redacted] out of logs. Use Oban."
    assert Helpers.Watcher.council_answer(seat_a.id) == nil

    # Seat B finishes later; council synthesis reads seat A's persisted DB column with zero Registry RAM.
    assert :ok = Helpers.finish_council_member(cid, seat_b.id, {:answered, "Agreed, use Oban."})

    assert eventually(fn ->
             Enum.any?(
               FakeHarness.prompts(log),
               &(&1["session"] == pm and
                   &1["text"] =~ "Council on durability review: 2 of 2 answered.")
             )
           end)

    summary =
      Enum.find_value(FakeHarness.prompts(log), fn p ->
        if p["session"] == pm and p["text"] =~ "Council on durability review", do: p["text"]
      end)

    assert summary =~ "Keep [redacted] out of logs. Use Oban."
    refute summary =~ "sk-council-leak"
    assert summary =~ "Agreed, use Oban."
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "PromiseWake fires when due_at arrives, marks reminded_at idempotently, and ReliabilitySweep heals unscheduled promises",
       %{seeded: s, log: log} do
    now = DateTime.utc_now()
    {:ok, thread} = Threads.create(s.triage, %{title: "Promise wake thread"}, by: :owner)
    sid = start!(s.pm, thread_id: thread.id)
    session = Repo.get!(Session, sid)

    due_at = DateTime.add(now, -30, :second)

    {:ok, promise} =
      Commitment.track_promise(session, %{
        summary: "Verify deploy healthz",
        next_action: "Run curl /healthz",
        due_at: due_at
      })

    assert [job] = all_enqueued(worker: PromiseWake, args: %{"promise_id" => promise.id})

    # Running PromiseWake delivers once and sets reminded_at.
    assert :open in Promise.statuses()
    assert :ok = PromiseWake.perform(%Oban.Job{args: job.args})
    reloaded = Repo.get!(Promise, promise.id)
    assert reloaded.reminded_at != nil

    assert eventually(fn ->
             Enum.any?(
               FakeHarness.prompts(log),
               &(&1["session"] == sid and &1["text"] =~ "Commitment due: Verify deploy healthz.")
             )
           end)

    count_after_first =
      Repo.aggregate(
        from(r in Inbox.Row, where: r.message_id == ^PromiseWake.message_id(promise.id)),
        :count
      )

    assert count_after_first == 1

    # Re-running PromiseWake is strictly idempotent (never double-wakes).
    assert :ok = perform_job(PromiseWake, job.args)

    assert Repo.aggregate(
             from(r in Inbox.Row, where: r.message_id == ^PromiseWake.message_id(promise.id)),
             :count
           ) == 1

    # Create another overdue unreminded promise and delete all Oban jobs; ReliabilitySweep heals it.
    {:ok, stranded} =
      Commitment.track_promise(session, %{
        summary: "Check nightly backup",
        due_at: DateTime.add(now, -120, :second)
      })

    Repo.delete_all(Oban.Job)
    report = ReliabilitySweep.run(now)
    assert stranded.id in report.promises
    assert_enqueued(worker: PromiseWake, args: %{"promise_id" => stranded.id})
  end

  @tag spec: "ontic.tools.remote_messages"
  test "PeerOutboxDrain wakes sending session when an outbox message expires or permanently fails",
       %{seeded: s, log: log} do
    sid = start!(s.pm)
    await_event(sid, {:session_started, _})
    now = DateTime.utc_now()

    {:ok, expiring} =
      Outbox.enqueue(
        %{
          message_id: "msg-exp-" <> Ecto.UUID.generate(version: 7),
          sender_session_id: sid,
          sender_agent_id: s.pm.id,
          sender_name: "Triage PM",
          sender_domain: :work,
          target_instance: "annex",
          target_ref: "env-pm",
          via: "messages.send",
          body: "Are you up?"
        },
        now
      )

    assert_enqueued(worker: PeerOutboxDrain, args: %{"instance" => "annex"})

    # This machine cannot push to annex. The row waits for annex to pull it, and
    # the job does not start itself again.
    Repo.delete_all(Oban.Job)
    assert :ok = PeerOutboxDrain.perform(%Oban.Job{args: %{"instance" => "annex"}})
    refute_enqueued(worker: PeerOutboxDrain)
    assert %{status: :queued} = Repo.get!(Outbox, expiring.id)

    # Age past 24h TTL and run PeerOutboxDrain.
    Repo.update_all(from(o in Outbox, where: o.id == ^expiring.id),
      set: [expires_at: DateTime.add(now, -60, :second)]
    )

    assert :ok = PeerOutboxDrain.perform(%Oban.Job{args: %{"instance" => "annex"}})
    assert %{status: :expired, body: nil} = Repo.get!(Outbox, expiring.id)

    assert eventually(fn ->
             Enum.any?(
               FakeHarness.prompts(log),
               &(&1["session"] == sid and &1["text"] =~ "expired after 24 hours")
             )
           end)

    # Permanent failure with notify: true also wakes the sender cleanly.
    {:ok, failing} =
      Outbox.enqueue(
        %{
          message_id: "msg-fail-" <> Ecto.UUID.generate(version: 7),
          sender_session_id: sid,
          sender_agent_id: s.pm.id,
          sender_name: "Triage PM",
          sender_domain: :work,
          target_instance: "annex",
          target_ref: "missing-agent",
          via: "messages.send",
          body: "Ping"
        },
        now
      )

    assert :ok = Outbox.failed!(failing, "No agent goes by missing-agent.", notify: true)
    assert %{status: :failed, body: nil} = Repo.get!(Outbox, failing.id)

    assert eventually(fn ->
             Enum.any?(
               FakeHarness.prompts(log),
               &(&1["session"] == sid and &1["text"] =~ "No agent goes by missing-agent.")
             )
           end)
  end

  @tag spec: "ontic.workers.req.pm_handoffs"
  test "PmHandoffSweep uses capped exponential backoff and recovers instead of permanently wedging after 3 attempts" do
    u = System.unique_integer([:positive])
    dir = Ontic.TestTmp.board!(Path.join(Ontic.TestTmp.dir!("pm-rec"), "b-#{u}"))

    {:ok, project} =
      Projects.create(:owner, %{
        name: "PMRec #{u}",
        slug: "pmrec-#{u}",
        domain: :work,
        workdir: dir
      })

    {:ok, pm} = Ontic.Projects.Lead.ensure(:owner, project)
    project = Repo.reload!(project)
    {:ok, sha} = Ontic.Bw.Boards.head_sha(dir)
    {:ok, _} = Ontic.Bw.add_board_path(:owner, dir, :work, watch_on_home: false)

    Store.put_for_test(%{path: dir, domain: :work, sha: sha}, [
      %{"id" => "rec-1", "title" => "Recoverable ticket", "status" => "open"}
    ])

    assert {:ok, row} =
             Commitment.command(project.id, pm.id, "general", "mid-rec", "accept rec-1 0 Ship it")

    Repo.update_all(from(c in Commitment, where: c.id == ^row.id),
      set: [dispatch_after: DateTime.add(DateTime.utc_now(), -10, :second)]
    )

    fail = fn _, _, _, _ -> {:error, :not_live} end

    # Four consecutive failures never nil out retry_at (capped exponential backoff continues).
    for expected <- 1..4 do
      Handoffs.reconcile_project_id(project.id, fail)
      updated = Repo.get!(Commitment, row.id)
      assert updated.attempts == expected
      assert updated.retry_at != nil
      assert updated.failure == if(expected > 2, do: "PM delivery failed")

      Repo.update_all(from(c in Commitment, where: c.id == ^row.id),
        set: [retry_at: DateTime.add(DateTime.utc_now(), -1, :second)]
      )
    end

    # When delivery recovers on attempt 5, the commitment clears failure and advances generation!
    succeed = fn _, _, _, _ -> :ok end
    Handoffs.reconcile_project_id(project.id, succeed)
    recovered = Repo.get!(Commitment, row.id)
    assert recovered.failure == nil
    assert recovered.generation == 1

    # Workers.Server.reconcile/1 enqueues PmHandoffSweep durably on :orchestration.
    Ontic.Workers.Server.reconcile(project.id)

    assert_enqueued(
      worker: PmHandoffSweep,
      queue: :orchestration,
      args: %{"project_id" => project.id}
    )

    assert :ok = PmHandoffSweep.perform(%Oban.Job{args: %{"project_id" => project.id}})
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "delivery queues, quota-aware snooze, PrWatchPoll error surfacing, and ReliabilitySweep healing",
       %{seeded: s, log: log} do
    now = DateTime.utc_now()

    # HelperDeliver & WorkerNotify run on :delivery with 10 attempts & ~45m backoff.
    assert HelperDeliver.__opts__()[:queue] == :delivery
    assert HelperDeliver.__opts__()[:max_attempts] == 10
    assert WorkerNotify.__opts__()[:queue] == :delivery
    assert WorkerNotify.__opts__()[:max_attempts] == 10
    assert Enum.sum(for a <- 1..9, do: HelperDeliver.backoff(%Oban.Job{attempt: a})) >= 2_400
    assert Enum.sum(for a <- 1..9, do: WorkerNotify.backoff(%Oban.Job{attempt: a})) >= 2_400

    # HoldDeliveryReconcile runs on :delivery and ReliabilitySweep enqueues it when intents wait.
    assert HoldDeliveryReconcile.__opts__()[:queue] == :delivery
    sid = start!(s.pm)
    await_event(sid, {:session_started, _})
    pm_session = Repo.get!(Session, sid)

    {:ok, %{hold: ref}} =
      Tools.call(ToolsHelpers.ctx(pm_session), "outbox.draft", %{
        "kind" => "slack_message",
        "body" => "Hello",
        "to" => "C123"
      })

    hold = Repo.get_by!(Holds.Hold, ref: ref)

    {:ok, _} =
      Ontic.Ledger.transact(:owner, "test.approve_hold", fn _change ->
        Repo.update_all(from(h in Holds.Hold, where: h.id == ^hold.id), set: [status: :approved])
        Repo.insert!(%Holds.Delivery{hold_id: hold.id})
        {:ok, :approved}
      end)

    # Stale RemoteNotify watch against an online peer snapshot missing the worker.
    FleetStub.use_stub!()
    FleetStub.peer!("annex", %{status: :online, snapshot: %{"workers" => []}})
    FleetStub.write_key!("annex", "work-key", :agent_work)
    File.mkdir_p!(Path.dirname(Ontic.Instances.peers_path()))

    File.write!(
      Ontic.Instances.peers_path(),
      Jason.encode!([
        %{"name" => "annex", "ssh_target" => "me@annex", "allowed_domains" => ["work"]}
      ])
    )

    File.chmod!(Ontic.Instances.peers_path(), 0o600)

    Req.Test.stub(Ontic.Req, fn conn ->
      Req.Test.json(conn, %{"workers" => [%{"state" => "ended"}]})
    end)

    {:ok, rwatch} = RemoteNotify.register("annex", "bw-remote-stale", pm_session, nil)

    Repo.delete_all(Oban.Job)
    report = ReliabilitySweep.run(now)

    assert report.hold_deliveries == true
    assert_enqueued(worker: HoldDeliveryReconcile, queue: :delivery)
    assert :ok = HoldDeliveryReconcile.perform(%Oban.Job{args: %{}})
    assert rwatch.id in report.remote_watches
    assert Repo.get!(RemoteNotify, rwatch.id).status == :notified

    assert eventually(fn ->
             Enum.any?(
               FakeHarness.prompts(log),
               &(&1["session"] == sid and &1["text"] =~ "bw-remote-stale on annex is now ended")
             )
           end)

    # PrWatchPoll.perform/1 surfaces unexpected errors to Oban retry instead of returning :ok.
    Repo.insert!(%PrWatcher.Watch{
      repo_slug: "octocat/ontic",
      pr_number: 888,
      domain: :personal,
      target_kind: :agent,
      target_ref: s.pm.id,
      status: :active,
      expires_at: DateTime.add(now, 86_400, :second)
    })

    put_env(PrWatcher.Poller,
      hooks: %{before_keep: fn _ -> raise "unexpected db/transport blowup" end}
    )

    assert {:error, {:exception, %RuntimeError{message: "unexpected db/transport blowup"}, _}} =
             PrWatchPoll.perform(%Oban.Job{args: %{"account" => "personal-account"}})
  end
end
