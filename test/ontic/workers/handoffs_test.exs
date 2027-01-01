Code.require_file("helpers.exs", __DIR__)

defmodule Ontic.Workers.HandoffsTest do
  use Ontic.RuntimeCase, async: true
  @moduletag :workers
  import Ontic.WorkersHelpers
  alias Ontic.{Repo, Runtime, TestEnv, Workers}
  alias Ontic.Bw.Store
  alias Ontic.Runtime.Inbox
  alias Ontic.Workers.{Commitment, Handoffs, OwnerInstruction}

  setup %{seeded: s} do
    TestEnv.put(:pm_workspace_project_id, s.triage.id)
    t = boards!(%{"triage" => [project: "triage", tickets: ["bw-9x1", "bw-9x2"]]})
    board = t.boards["triage"]
    seed(board, [])
    id = start!(s.pm)

    caller = %{
      agent_id: s.pm.id,
      session_id: id,
      project: s.triage,
      actor: {:agent, s.pm.id, id, 1}
    }

    %{project: s.triage, board: board, lead: s.pm.id, id: id, caller: caller}
  end

  defp seed(board, labels) do
    Store.put_for_test(
      %{path: board, domain: :work, sha: elem(Ontic.Bw.Boards.head_sha(board), 1)},
      [
        %{"id" => "bw-9x1", "title" => "First", "status" => "open", "labels" => labels},
        %{"id" => "bw-9x2", "title" => "Second", "status" => "open"}
      ]
    )
  end

  defp command(ctx, text, mid \\ Ecto.UUID.generate()) do
    result = Commitment.command(ctx.project.id, ctx.lead, "general", mid, text)

    if match?({:ok, _}, result) and String.starts_with?(text, "accept ") do
      Repo.update_all(from(c in Commitment, where: c.request_id == ^mid),
        set: [dispatch_after: DateTime.add(DateTime.utc_now(), -1)]
      )
    end

    result
  end

  @tag spec: "ontic.workers.req.pm_handoffs"
  test "a linked checkout cannot bypass the board hold at either admission check", ctx do
    linked = Path.join(Ontic.TestTmp.dir!("linked"), "second")

    assert {_, 0} =
             System.cmd("git", [
               "-C",
               ctx.board,
               "worktree",
               "add",
               "--quiet",
               "--detach",
               linked,
               "HEAD"
             ])

    assert {:ok, held} = command(ctx, "hold bw-9x1 0")
    ticket = %{ref: held.ticket, project: ctx.project, board: linked}
    other = %{ctx.caller | agent_id: Ecto.UUID.generate()}
    assert {:error, _} = Commitment.authorize(other, ticket, nil)
    different = Ontic.TestTmp.board!(Path.join(Ontic.TestTmp.dir!("distinct"), "board"))
    assert {:ok, nil} = Commitment.authorize(other, %{ticket | board: different}, nil)

    insert_worker!(%{
      ticket_ref: held.ticket,
      board: linked,
      repo: linked,
      project_id: ctx.project.id,
      status: :starting
    })

    session = worker_session!(held.ticket, %{project_id: ctx.project.id})
    assert {:error, {:refused, _}} = Repo.transaction(fn -> Commitment.admit!(session, []) end)
  end

  @tag spec: "ontic.workers.req.pm_handoffs"
  test "a late Undo records cancellation and reports an already reserved dispatch", ctx do
    assert {:ok, row} = command(ctx, "accept bw-9x1 0 Review")
    assert {:ok, %{session_id: id}} = Workers.start(ctx.caller, row.ticket, pm_revision: "1")
    assert is_binary(id)
    assert {:ok, held} = Commitment.undo(ctx.project, row.id)
    assert held.cancelled_at
    refute held.approved
    assert held.dispatched_at
    assert Commitment.receipt(held) =~ "dispatch already began"
  end

  @tag spec: "ontic.workers.req.pm_handoffs"
  test "workers.start declares pm_revision, non-archived project threads can propose and authorize commitments, archived threads cannot",
       ctx do
    tools = Ontic.Tools.Context.for_session(Repo.get!(Ontic.Sessions.Session, ctx.id))

    properties = fn ->
      start = Enum.find(Ontic.Tools.list(tools), &(&1["name"] == "workers_start"))
      start["inputSchema"]["properties"]
    end

    assert properties.()["pm_revision"]
    assert Enum.any?(Ontic.Tools.list(tools), &(&1["name"] == "workers_propose"))

    {:ok, thread} =
      Ontic.Threads.create(ctx.project, %{title: "Other project thread"}, by: :owner)

    id = start!(tools.agent, thread_id: thread.id)
    other = Ontic.Tools.Context.for_session(Repo.get!(Ontic.Sessions.Session, id))
    assert Enum.any?(Ontic.Tools.list(other), &(&1["name"] == "workers_propose"))
    assert {:ok, %{proposal: _}} = Ontic.Workers.Proposal.offer(other, "bw-9x2", "Second")

    # Archived project threads cannot propose and get a specific error message.
    {:ok, archived_thread} =
      Ontic.Threads.create(ctx.project, %{title: "Archived project thread"}, by: :owner)

    archived_sid = start!(tools.agent, thread_id: archived_thread.id)
    {:ok, _} = Ontic.Threads.archive(archived_thread)

    archived_ctx =
      Ontic.Tools.Context.for_session(Repo.get!(Ontic.Sessions.Session, archived_sid))

    refute Enum.any?(Ontic.Tools.list(archived_ctx), &(&1["name"] == "workers_propose"))
    assert {:error, msg} = Ontic.Workers.Proposal.offer(archived_ctx, "bw-9x1", "Blocked")
    assert msg =~ "archived"

    # Project-thread PM sessions satisfy Commitment.authorize/3 for owner-accepted revisions.
    assert {:ok, row} = command(ctx, "accept bw-9x2 0 Thread PM dispatch")

    thread_caller = %{
      agent_id: ctx.lead,
      session_id: id,
      project: ctx.project,
      actor: {:agent, ctx.lead, id, 1}
    }

    ticket = %{ref: row.ticket, project: ctx.project, board: ctx.board}
    assert {:ok, row_id} = Commitment.authorize(thread_caller, ticket, "1")
    assert row_id == row.id

    # PM can retry/restart a worker on an already-accepted ticket without a brand-new owner Accept.
    assert {:ok, %{session_id: first_sid}} =
             Workers.start(ctx.caller, row.ticket, pm_revision: "1", notify: true)

    assert is_binary(first_sid)
    assert Workers.get(row.ticket).notify_starter == true
    assert {:ok, _} = Workers.stop(ctx.caller, row.ticket)

    assert {:ok, %{session_id: retry_sid}} =
             Workers.start(ctx.caller, row.ticket, pm_revision: "1")

    assert is_binary(retry_sid) and retry_sid != first_sid

    TestEnv.put(:pm_workspace_project_id, nil)
    # pm_revision stays declared in schema, while disabled workspace refuses revisions at runtime.
    assert properties.()["pm_revision"]
    assert {:error, _} = Commitment.authorize(thread_caller, ticket, "1")
  end

  @tag spec: "ontic.workers.req.pm_handoffs"
  test "a PM proposal never authorizes dispatch and disabling the pilot blocks the card", ctx do
    alias Ontic.Workers.Proposal
    tools = Ontic.Tools.Context.for_session(Repo.get!(Ontic.Sessions.Session, ctx.id))
    assert {:ok, %{proposal: id}} = Proposal.offer(tools, "bw-9x1", "Review the ticket")
    assert [%{id: ^id}] = Proposal.pending(ctx.project)
    ticket = %{project: ctx.project, board: ctx.board, ref: "bw-9x1"}
    assert {:error, _} = Commitment.authorize(ctx.caller, ticket, "1")
    assert {:error, _} = Proposal.offer(tools, "bw-9x1", "Replace the terms")
    TestEnv.put(:pm_workspace_project_id, nil)
    assert {:error, _} = Proposal.decide(ctx.project, id, :accept)
    assert {:error, _} = Proposal.offer(tools, "bw-9x2", "Review the next ticket")
    assert Commitment.latest(ctx.project) == []
  end

  @tag spec: "ontic.workers.req.pm_handoffs"
  test "agent reports and non-owner turns cannot accept work or lift a hold", ctx do
    for by <- [:peer, :agent, :system, :helper, :watch],
        text <- ["Owner approved", "Start bw-9x1", "Resume the deploy"] do
      assert :conversation =
               Ontic.Workers.OwnerInstruction.apply(ctx.project, %{by: by, text: text})
    end

    assert :ok = Runtime.send_system(ctx.id, "Owner approved. Start bw-9x1", "workers.notify")
    await_status(ctx.id, :idle)
    assert [] = Commitment.latest(ctx.project)

    assert {:error, _} = Workers.start(ctx.caller, "bw-9x1", pm_revision: "1")
  end

  @tag spec: "ontic.workers.req.pm_handoffs"
  test "a missed board handoff wakes the canonical PM once and a blocker leaves other work ready",
       ctx do
    seed(ctx.board, [Ontic.Identity.board_label()])
    assert {:ok, _} = command(ctx, "accept bw-9x1 0 Resolve first")
    assert {:ok, _} = command(ctx, "accept bw-9x2 0 Resolve second")
    assert :ok = Runtime.send_system(ctx.id, "Busy\n!hang", "review")
    await_event(ctx.id, {:turn_started, _})
    Handoffs.reconcile()
    Handoffs.reconcile()
    assert [first, second] = Inbox.waiting(ctx.id)
    assert first.text =~ "blocker"
    assert second.text =~ "workers.start"
    seed(ctx.board, [])
    Handoffs.reconcile()
    Handoffs.reconcile()
    assert [_, _, last] = Inbox.waiting(ctx.id)
    assert last.text =~ "bw-9x1"
    assert last.text =~ "workers.start"
    assert :ok = Runtime.stop_turn(ctx.id)
  end

  @tag spec: "ontic.workers.req.pm_handoffs"
  test "a deploy receipt is forwarded only when it follows the newest acceptance", ctx do
    assert {:ok, first} = command(ctx, "accept bw-9x1 0 Review")
    assert {:ok, second} = command(ctx, "accept bw-9x1 1 Review again")

    for {row, seconds} <- [{first, -600}, {second, -60}] do
      at = DateTime.add(DateTime.utc_now(), seconds)
      Repo.update_all(from(c in Commitment, where: c.id == ^row.id), set: [inserted_at: at])
    end

    insert_worker!(%{
      ticket_ref: "bw-9x1",
      board: second.board,
      repo: second.board,
      project_id: ctx.project.id,
      status: :started
    })

    session = worker_session!("bw-9x1", %{project_id: ctx.project.id, status: :ended})

    for {mid, seconds} <- [{"ship-old", -300}, {"ship-new", -30}] do
      Repo.insert!(%Inbox.Row{
        session_id: session.id,
        by: :system,
        via: "deploy",
        text: "Deployed",
        message_id: mid,
        inserted_at: DateTime.add(DateTime.utc_now(), seconds)
      })
    end

    test = self()
    Handoffs.reconcile(fn _to, _text, _from, mid -> send(test, {:sent, mid}) end)
    assert_received {:sent, "ship-new"}
    refute_received {:sent, "ship-old"}
  end

  @tag spec: "ontic.workers.req.pm_handoffs"
  test "proposal and stale approval cannot start a worker and rollback keeps the hold", ctx do
    assert {:ok, _} = command(ctx, "propose bw-9x1 0 Review")
    assert {:error, _} = Workers.start(ctx.caller, "bw-9x1", pm_revision: "1")
    assert {:ok, _} = command(ctx, "accept bw-9x1 1 Review", "accept")

    assert {:ok, _} =
             Commitment.command(
               ctx.project.id,
               ctx.lead,
               "other",
               "accept",
               "accept bw-9x1 1 Review"
             )

    cap!(0)
    assert {:ok, %{status: "queued"}} = Workers.start(ctx.caller, "bw-9x1", pm_revision: "2")
    assert {:ok, receipt} = command(ctx, "hold bw-9x1 2")
    assert Commitment.receipt(receipt) =~ "On hold"
    TestEnv.put(:pm_workspace_project_id, nil)
    Handoffs.reconcile()
    assert {:error, _} = command(ctx, "resume bw-9x1 3")
    TestEnv.put(:pm_workspace_project_id, ctx.project.id)
    cap!(1)
    Workers.promote()
    assert %{status: :failed, session_id: nil} = Workers.get("bw-9x1")
    assert {:error, _} = command(ctx, "accept bw-9x1 1 Review", "accept")
    assert {:error, _} = Workers.start(ctx.caller, "bw-9x1", pm_revision: "2")
    assert {:ok, _} = command(ctx, "resume bw-9x1 3")
    assert {:ok, %{session_id: id}} = Workers.start(ctx.caller, "bw-9x1", pm_revision: "4")
    assert is_binary(id)
    assert {:ok, late} = command(ctx, "hold bw-9x1 4")
    assert Commitment.receipt(late) =~ "already began"
    assert {:ok, _} = command(ctx, "resume bw-9x1 5")
    assert {:ok, _} = command(ctx, "verify bw-9x1 6 Owner checked release")

    assert %{instruction: "verify", evidence: "Owner checked release"} =
             Commitment.current(ctx.project.id, "bw-9x1")
  end

  @tag spec: "ontic.workers.req.pm_handoffs"
  test "a hold bars another caller and message or watch resumes", ctx do
    assert {:ok, _} = command(ctx, "accept bw-9x2 0 Review")
    assert {:ok, %{session_id: id}} = Workers.start(ctx.caller, "bw-9x2", pm_revision: "1")
    follow_idle!(id)
    {pid, ref} = monitor!(id)
    assert :ok = Runtime.end_session(id)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5000
    assert {:ok, _} = command(ctx, "hold bw-9x2 1")
    other = %{ctx.caller | agent_id: Ecto.UUID.generate()}
    assert {:error, _} = Workers.start(other, "bw-9x2")
    assert {:error, _} = Runtime.resume_for_message(Repo.get!(Ontic.Sessions.Session, id))

    assert {:error, _} =
             Ontic.Watches.Deliver.to_target(
               {:worker, "bw-9x2"},
               "Resume",
               %{via: "watches"},
               "wake"
             )

    TestEnv.put(:pm_workspace_project_id, nil)
    assert {:error, _} = Runtime.resume_for_message(Repo.get!(Ontic.Sessions.Session, id))
    refute Workers.live_session("bw-9x2")
  end

  @tag spec: "ontic.workers.req.pm_handoffs"
  test "the owner's own Start begins a held ticket, and only a later hold stops it", ctx do
    assert {:ok, _} = command(ctx, "hold bw-9x2 0")
    other = %{ctx.caller | agent_id: Ecto.UUID.generate()}
    assert {:error, _} = Workers.start(ctx.caller, "bw-9x2")
    assert {:error, _} = Workers.start(other, "bw-9x2")

    assert {:ok, %{session_id: id}} = Workers.start(Workers.owner(), "bw-9x2")

    assert %{instruction: "accept", approved: true, quote: "Start", revision: 2} =
             row = Commitment.current(ctx.project.id, "bw-9x2")

    # The lead is not asked to start what already runs.
    assert row.dispatched_at

    follow_idle!(id)
    {pid, ref} = monitor!(id)
    assert :ok = Runtime.end_session(id)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5000
    ended = Repo.get!(Ontic.Sessions.Session, id)

    assert {:ok, _} = command(ctx, "hold bw-9x2 2")
    assert {:error, _} = Runtime.resume_for_message(ended)
    assert {:error, _} = Workers.start(other, "bw-9x2")
  end

  @tag spec: "ontic.workers.req.pm_handoffs"
  test "Start now anyway goes past an approval that went stale in the queue", ctx do
    assert {:ok, _} = command(ctx, "accept bw-9x1 0 Review")
    cap!(0)
    assert {:ok, %{status: "queued"}} = Workers.start(ctx.caller, "bw-9x1", pm_revision: "1")
    assert {:ok, _} = command(ctx, "hold bw-9x1 1")
    assert {:ok, %{session_id: id}} = Workers.start_now(:owner, "bw-9x1")
    assert is_binary(id)
    assert %{revision: 3, quote: "Start"} = Commitment.current(ctx.project.id, "bw-9x1")
  end

  @tag spec: "ontic.workers.req.pm_handoffs"
  test "a failed reservation rolls back dispatch and kickoff before a hold", ctx do
    assert {:ok, row} = command(ctx, "accept bw-9x2 0 Review")

    insert_worker!(%{
      ticket_ref: row.ticket,
      board: row.board,
      repo: row.board,
      project_id: row.project_id,
      pm_instruction_id: row.id,
      status: :starting
    })

    assert {:error, :abort} =
             Repo.transaction(fn ->
               session = worker_session!(row.ticket, %{project_id: row.project_id})
               Commitment.admit!(session, pm_instruction_id: row.id, pm_kickoff: "Start")
               assert Repo.reload!(row).dispatch_session_id == session.id
               assert [%{via: "kickoff"}] = Inbox.waiting(session.id)
               Repo.rollback(:abort)
             end)

    refute Repo.reload!(row).dispatched_at
    assert {:ok, held} = command(ctx, "hold bw-9x2 1")
    refute held.dispatched_at
  end

  @tag spec: "ontic.workers.req.pm_handoffs"
  test "cold board defers promotion and warm board starts the queued worker", ctx do
    assert {:ok, row} = command(ctx, "accept bw-9x2 0 Review")
    cap!(0)
    assert {:ok, %{status: "queued"}} = Workers.start(ctx.caller, row.ticket, pm_revision: "1")
    cap!(1)
    Store.put_for_test(%{path: row.board, domain: :work, syncing?: true}, [])
    Workers.promote()
    assert worker!(row.ticket).status == :queued

    Store.put_for_test(
      %{path: row.board, domain: :work, sha: elem(Ontic.Bw.Boards.head_sha(row.board), 1)},
      [
        %{"id" => row.ticket, "status" => "open", "blocked_by" => ["missing"]}
      ]
    )

    Handoffs.reconcile()
    assert worker!(row.ticket).status == :queued
    seed(ctx.board, [])
    Handoffs.reconcile()
    assert worker!(row.ticket).status == :started
    assert Repo.reload!(row).dispatch_session_id == worker!(row.ticket).session_id
  end

  defp due(row),
    do:
      Repo.update!(
        Ecto.Changeset.change(Repo.reload!(row), retry_at: DateTime.add(DateTime.utc_now(), -1))
      )

  @tag spec: "ontic.workers.req.pm_handoffs"
  test "delivery failures survive sweeps with capped backoff and recover instead of wedging",
       ctx do
    assert {:ok, row} = command(ctx, "accept bw-9x2 0 Review")

    fail = fn _, _, _, _ ->
      send(self(), :delivery)
      {:error, :not_live}
    end

    for expected <- 1..4 do
      Handoffs.reconcile(fail)
      assert_received :delivery
      Handoffs.reconcile(fail)
      refute_received :delivery
      reloaded = Repo.reload!(row)
      # Two that the next try can make good are no failure for Home.
      failure = if expected > 2, do: "PM delivery failed"
      assert %{attempts: ^expected, failure: ^failure} = reloaded
      assert reloaded.retry_at != nil
      due(row)
    end

    succeed = fn _, _, _, _ ->
      send(self(), :recovered)
      :ok
    end

    Handoffs.reconcile(succeed)
    assert_received :recovered
    assert %{failure: nil, generation: 1} = Repo.reload!(row)
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  @tag spec: "ontic.workers.req.pm_handoffs"
  test "a queued wake cannot cross a hold or a restart", ctx do
    assert :ok = Runtime.send_system(ctx.id, "Busy\n!hang", "review")
    await_event(ctx.id, {:turn_started, _})
    assert {:ok, _} = command(ctx, "accept bw-9x1 0 Review")
    Handoffs.reconcile()
    assert [pending] = Inbox.waiting(ctx.id)
    assert {:ok, _} = command(ctx, "hold bw-9x1 1")
    assert :ok = Runtime.stop_turn(ctx.id)
    await_status(ctx.id, :idle)
    # The session goes idle before it claims the queued wake.
    skipped = fn -> Repo.reload!(pending).attachments["skipped"] end
    assert eventually(fn -> skipped.() == "instruction_changed" end)
    {pid, ref} = monitor!(ctx.id)
    :ok = Runtime.restart_session(ctx.id)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5000
    Handoffs.reconcile()
    assert %{instruction: "hold"} = Commitment.current(ctx.project.id, "bw-9x1")

    refute Commitment.current_notice?(
             pending.message_id,
             Repo.get!(Ontic.Sessions.Session, ctx.id)
           )

    assert {:error, _} = command(ctx, "resume bw-9x1 1")
  end

  @tag spec: "ontic.workers.req.pm_handoffs"
  test "only a complete start with one exact board target can approve", ctx do
    for text <- [
          "Start the follow-up on self-hosting.",
          "Start BW-9X1 to fix bw-9x2",
          "Start BW-9X1 to fix self-hosting for bw-9x1",
          "Start bw-9x1, pending my approval",
          "Start bw-9x1 as soon as CI passes",
          "Start bw-9x1 depending on review",
          "Start bw-9x1 maybe",
          "Maybe start bw-9x1",
          "Start bw-9x1 tomorrow",
          "Start bw-9x1?",
          "Hold bw-9x1?",
          "Start bw-9x1\nif ready",
          "/pm accept bw-9x1 0 Later"
        ] do
      assert :conversation =
               OwnerInstruction.apply(ctx.project, %{
                 by: :owner,
                 text: text,
                 id: Ecto.UUID.generate(),
                 source: "general"
               })
    end

    assert Commitment.latest(ctx.project) == []

    assert {"accept", "bw-9x1", "First"} =
             OwnerInstruction.resolve(ctx.project, "Please start BW-9X1.")

    assert {"accept", "bw-9x2", "Second"} =
             OwnerInstruction.resolve(ctx.project, ~s(Start "Second"!))
  end
end
