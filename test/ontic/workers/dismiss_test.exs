Code.require_file("helpers.exs", __DIR__)

defmodule Ontic.Workers.DismissTest do
  # Stop on a worker whose session already ended (ontic.workers.stop): it is
  # marked stopped, leaves the lists that show stuck workers, and comes back
  # when a session of it runs again.
  use Ontic.RuntimeCase, async: true

  @moduletag :workers

  import Ontic.WorkersHelpers

  alias Ontic.{Agents, Repo, Runtime, Tools, ToolsHelpers, Workers}
  alias Ontic.Agents.Presence
  alias Ontic.Ledger.Change
  alias Ontic.Sessions.Session
  alias Ontic.Watches.Watch

  defp ref, do: "bw-ds#{System.unique_integer([:positive])}"

  # A worker with a live session, which `ended!/2` ends as `reason`.
  defp live!(s) do
    ref = ref()
    session = worker_session!(ref, %{project_id: s.triage.id})

    insert_worker!(%{
      ticket_ref: ref,
      title: "Finished work",
      repo: "/tmp/triage",
      worktree: "/tmp/triage-#{ref}",
      domain: :work,
      project_id: s.triage.id,
      status: :started,
      session_id: session.id
    })

    {ref, session}
  end

  defp ended!(session, reason) do
    session
    |> Ecto.Changeset.change(status: :ended, end_reason: reason, ended_at: DateTime.utc_now())
    |> Repo.update!()
  end

  defp change!(ref, attrs) do
    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "A worker for the test", fn _change ->
        {:ok, ref |> worker!() |> Ecto.Changeset.change(attrs) |> Repo.update!()}
      end)
  end

  defp rail(ref), do: Enum.find(Presence.threads(Agents.list()), &(&1.ref == ref))

  defp sidebar(ctx, ref) do
    now = DateTime.add(DateTime.utc_now(), 1, :minute)

    {:ok, %{threads: rows}} =
      Tools.call(%{ctx | now: now}, "status.threads", %{"q" => ref, "status" => "all"})

    Enum.map(rows, &{&1.to, &1.status})
  end

  @tag spec: "ontic.workers.stop"
  @tag spec: "ontic.workers.scenario.dismiss_ended_worker"
  test "a crashed or quota-ended worker leaves the sidebar once stopped, and keeps its history",
       %{
         seeded: s
       } do
    pm = ToolsHelpers.session!(s.pm)
    ctx = ToolsHelpers.ctx(pm)

    for reason <- [:crashed, :quota] do
      {ref, session} = live!(s)

      {:ok, %{watch: %{id: watch}}} =
        Tools.call(ToolsHelpers.ctx(session), "watches.create", %{
          "label" => "CI",
          "interval_seconds" => 120
        })

      session = ended!(session, reason)
      assert rail(ref).presence == :stuck
      assert sidebar(ctx, ref) == [{ref, :stuck}]
      Phoenix.PubSub.subscribe(Ontic.PubSub, Presence.topic())

      assert {:ok, %{status: "dismissed", message: message}} =
               Tools.call(ctx, "workers.stop", %{"ticket_ref" => ref})

      assert message =~ "Its worktree /tmp/triage-#{ref}"
      assert_received {:thread_changed, {:worker, ^ref}}

      assert rail(ref) == nil
      assert sidebar(ctx, ref) == []
      assert %{state: :stopped, stopper: "Triage PM"} = Workers.for_thread(ref)
      assert [%{state: "ended", stopped_by: "Triage PM"}] = Workers.status(ref)
      assert Repo.reload!(session) == session
      assert %Watch{status: :cancelled, end_reason: :worker_stopped} = Repo.get!(Watch, watch)

      change = Repo.one!(from c in Change, where: c.reason == ^"Dismissed the worker on #{ref}")
      assert {change.actor_kind, change.actor_id} == {:agent, s.pm.id}
    end
  end

  @tag spec: "ontic.workers.stop"
  test "a second stop changes nothing, and one that never started still answers an error", %{
    seeded: s
  } do
    {ref, session} = live!(s)
    ended!(session, :finished)
    assert {:ok, %{status: "dismissed"}} = Workers.stop(Workers.owner(), ref)
    stopped = worker!(ref)
    assert stopped.stopped_at

    assert {:ok, %{status: "dismissed", message: message}} = Workers.stop(Workers.owner(), ref)
    assert message =~ "It was already stopped."
    assert worker!(ref) == stopped

    failed = ref()
    insert_worker!(%{ticket_ref: failed, repo: "/tmp/triage", domain: :work, status: :failed})
    assert {:error, "#{failed} is not running."} == Workers.stop(Workers.owner(), failed)
    assert worker!(failed).status == :failed
  end

  @tag spec: "ontic.workers.stop"
  test "Dismiss clears a worker that never started, and an old page starts it no more", %{
    seeded: s
  } do
    ref = ref()

    insert_worker!(%{
      ticket_ref: ref,
      repo: "/tmp/triage",
      domain: :work,
      project_id: s.triage.id,
      status: :failed,
      error: "No such branch."
    })

    listed = fn ->
      now = Workers.index(s.triage.id, nil, 25, :initial, :all, nil)
      {Enum.find(now, &(&1.id == ref)).state, Workers.for_thread(ref).state}
    end

    assert listed.() == {:failed, :failed}
    assert {:ok, %{status: "dismissed"} = answer} = Workers.dismiss(Workers.owner(), ref)
    assert answer.message == "#{ref} is marked stopped. It never started."
    assert listed.() == {:stopped, :stopped}

    counts = Workers.index_counts(s.triage.id)
    assert Enum.any?(counts, &match?({_, "stopped", false, 1}, &1))
    refute Enum.any?(counts, &(elem(&1, 1) == "failed"))

    assert {:ok, %{message: again}} = Workers.dismiss(Workers.owner(), ref)
    assert again =~ "already stopped"
    assert {:error, "#{ref} is not waiting to start."} == Workers.start_now(:owner, ref)
    assert {:error, _why} = Workers.retry(Workers.owner(), ref, stuck: true)
    assert worker!(ref).status == :failed
  end

  @tag spec: "ontic.workers.stop"
  @tag spec: "ontic.web.shell.req.presence_words"
  test "a hold still waiting on them keeps a stopped worker in the sidebar", %{seeded: s} do
    {ref, session} = live!(s)
    ended!(session, :crashed)
    ask_hold!(session, System.unique_integer([:positive]) + 700_000)

    assert {:ok, _} = Workers.stop(Workers.owner(), ref)
    assert rail(ref).presence == :waiting
    assert sidebar(ToolsHelpers.ctx(ToolsHelpers.session!(s.pm)), ref) == [{ref, :waiting}]
  end

  @tag spec: "ontic.workers.stop"
  @tag spec: "ontic.workers.scenario.dismissed_worker_runs_again"
  test "a message that resumes a dismissed worker clears its stop, so a new crash shows", %{
    seeded: s
  } do
    ref = ref()
    boards!(%{"triage" => [project: "triage", tickets: [ref]]})
    %{bearer: bearer} = caller!(s.pm)
    first = follow_idle!(start_worker!(bearer, ref)["session_id"])
    :ok = Runtime.close(first)
    await_status(first, :ended)
    crash!(first)
    assert {:ok, _} = Workers.stop(Workers.owner(), ref)
    assert rail(ref) == nil

    {:ok, second} = Runtime.resume_for_message(Repo.get!(Session, first))
    assert %{stopped_at: nil, stopped_by_agent_id: nil} = worker!(ref)
    assert rail(ref)

    follow!(second)
    :ok = Runtime.end_session(second)
    await_status(second, :ended)
    crash!(second)
    assert rail(ref).presence == :stuck
    assert Workers.for_thread(ref).state == :ended
  end

  @tag spec: "ontic.workers.over_by_owner"
  test "an answer for a merged worker whose session ended resumes it", %{seeded: s} do
    ref = ref()
    boards!(%{"triage" => [project: "triage", tickets: [ref]]})
    %{bearer: bearer} = caller!(s.pm)
    first = follow_idle!(start_worker!(bearer, ref)["session_id"])
    change!(ref, stage: :merged, merged_at: DateTime.utc_now())
    :ok = Runtime.close(first)
    await_status(first, :ended)

    text = "Hold h-12 approved."
    assert :ok = Ontic.Holds.Notify.attempt(first, text, "hold decision", "hold-decision:12")
    assert %{parent_session_id: ^first} = Repo.get!(Session, Runtime.lookup({:worker, ref}))
  end

  @tag spec: "ontic.workers.stop"
  @tag spec: "ontic.web.shell.req.presence_words"
  test "a merged worker whose session ended stuck leaves the sidebar on its own, unless a hold waits",
       %{seeded: s} do
    ctx = ToolsHelpers.ctx(ToolsHelpers.session!(s.pm))

    for reason <- [:crashed, :quota] do
      {ref, session} = live!(s)
      session = ended!(session, reason)
      assert rail(ref).presence == :stuck

      change!(ref, stage: :merged)
      assert rail(ref) == nil
      assert sidebar(ctx, ref) == []
      assert Workers.for_thread(ref).state == :merged

      ask_hold!(session, System.unique_integer([:positive]) + 700_000)
      assert rail(ref).presence == :waiting
      assert sidebar(ctx, ref) == [{ref, :waiting}]
    end
  end

  @tag spec: "ontic.workers.broke_after_merge"
  test "a worker that breaks in its work after its merge reads stuck, and an old break stays quiet",
       %{seeded: s} do
    ctx = ToolsHelpers.ctx(ToolsHelpers.session!(s.pm))
    {ref, session} = live!(s)
    ended_at = DateTime.add(Workers.Worker.goes_on_since(), 30, :day)
    old = DateTime.add(Workers.Worker.goes_on_since(), -1, :day)

    end! = fn reason, at ->
      session
      |> Repo.reload!()
      |> Ecto.Changeset.change(status: :ended, end_reason: reason, ended_at: at)
      |> Repo.update!()
    end

    listed = fn ->
      now = Workers.index(s.triage.id, nil, 25, :initial, :all, nil)
      row = Enum.find(now, &(&1.id == ref))
      counts = for {_domain, state, _report, 1} <- Workers.index_counts(s.triage.id), do: state
      {row.state, Workers.for_thread(ref).state, counts}
    end

    change!(ref, stage: :merged, merged_at: DateTime.add(old, -1, :day))

    for {reason, state, counted} <- [
          {:quota, :ended_early, "ended_early"},
          {:crashed, :ended, "crashed"}
        ] do
      end!.(reason, ended_at)
      assert rail(ref).presence == :stuck
      assert sidebar(ctx, ref) == [{ref, :stuck}]
      assert listed.() == {state, state, [counted]}

      # It broke before a merged worker could go on, or before its merge.
      end!.(reason, old)
      assert rail(ref) == nil
      assert sidebar(ctx, ref) == []
      assert listed.() == {:merged, :merged, ["merged"]}
    end

    end!.(:crashed, ended_at)
    change!(ref, merged_at: DateTime.add(ended_at, 1, :hour))
    assert rail(ref) == nil

    end!.(:finished, DateTime.add(ended_at, 2, :hour))
    assert listed.() == {:merged, :merged, ["merged"]}
  end

  @tag spec: "ontic.workers.stop"
  @tag spec: "ontic.workers.scenario.stale_dismiss"
  test "a late Dismiss leaves a worker that runs or queued again alone", %{seeded: s} do
    {ref, first} = live!(s)
    ended!(first, :crashed)
    second = worker_session!(ref, %{project_id: s.triage.id})

    assert {:error, "#{ref} is running or queued again, so nothing was dismissed."} ==
             Workers.dismiss(Workers.owner(), ref)

    refute worker!(ref).stopped_at
    assert Repo.reload!(second) == second

    {queued, session} = live!(s)
    ended!(session, :crashed)
    change!(queued, status: :queued)

    assert {:error, "#{queued} is running or queued again, so nothing was dismissed."} ==
             Workers.dismiss(Workers.owner(), queued)

    assert %{status: :queued, stopped_at: nil} = worker!(queued)
  end

  @tag spec: "ontic.workers.stop"
  test "a stop made after a session began outlives that session's late start notice", %{seeded: s} do
    {ref, session} = live!(s)
    assert {:ok, %{status: "ended"}} = Workers.stop(Workers.owner(), ref)
    stopped = worker!(ref)

    :ok = Workers.resumed(session)
    assert worker!(ref) == stopped
    assert Session.ended?(Repo.reload!(session))

    :ok = Workers.resumed(worker_session!(ref, %{project_id: s.triage.id}))
    assert worker!(ref).stopped_at == nil
  end

  defp crash!(id), do: Repo.get!(Session, id) |> ended!(:crashed)

  describe "a pinned worker (ontic.web.shell.req.thread_pins)" do
    @describetag spec: "ontic.web.shell.req.thread_pins"

    test "keeps its row after it finished, until it is dismissed, and has it again with its next session",
         %{seeded: s} do
      {ref, session} = live!(s)
      assert %{pinned?: false, pinned_at: nil} = rail(ref)
      Phoenix.PubSub.subscribe(Ontic.PubSub, Presence.topic())
      assert {:ok, %{pinned_at: %DateTime{} = at}} = Workers.pin(ref)
      assert_received {:thread_changed, {:worker, ^ref}}
      # A second pin keeps the first time.
      assert {:ok, %{pinned_at: ^at}} = Workers.pin(ref)
      assert %{pinned?: true, pinned_at: ^at, presence: :working} = rail(ref)

      session = ended!(session, :finished)
      assert %{pinned?: true, presence: :off} = rail(ref)
      # Home's Your agents lists who is there, not what is over.
      rows = Presence.threads(Agents.list())
      refute Enum.any?(Ontic.Attention.presence_rows(rows), &(&1.slug == ref))
      row = Enum.find(Ontic.Attention.presence_rows(rows, open_threads: true), &(&1.slug == ref))
      assert %{open?: true, pinned?: true, pinned_at: ^at} = row

      ended!(session, :crashed)
      assert rail(ref).presence == :stuck
      assert {:ok, %{status: "dismissed"}} = Workers.dismiss(Workers.owner(), ref)
      assert rail(ref) == nil

      again = worker_session!(ref, %{project_id: s.triage.id})
      Workers.resumed(again)
      assert %{pinned?: true, pinned_at: ^at} = rail(ref)
      ended!(again, :finished)
      assert rail(ref).presence == :off
      assert {:ok, %{pinned_at: nil}} = Workers.unpin(ref)
      assert rail(ref) == nil
    end

    test "an Undo of an unpin brings the old time back, and an unknown worker is refused", %{
      seeded: s
    } do
      {ref, _session} = live!(s)
      {:ok, %{pinned_at: at}} = Workers.pin(ref)
      {:ok, _} = Workers.unpin(ref)
      changes = Repo.aggregate(Change, :count)
      assert {:ok, %{pinned_at: nil}} = Workers.unpin(ref)
      assert Repo.aggregate(Change, :count) == changes
      assert {:ok, %{pinned_at: ^at}} = Workers.pin(ref, at)
      assert {:error, "No worker is called bw-none here."} = Workers.pin("bw-none")
    end

    test "says who started it, and nobody when the owner did", %{seeded: s} do
      pm = ToolsHelpers.session!(s.pm)
      {:ok, thread} = Ontic.Threads.create(s.triage, %{title: "Juniper"}, by: :owner)
      in_thread = ToolsHelpers.session!(s.pm, %{thread_id: thread.id})
      {boss, boss_session} = live!(s)

      for {session, name} <- [
            {pm, "Triage PM"},
            {in_thread, "Juniper"},
            {boss_session, "Finished work"},
            {nil, nil}
          ] do
        {ref, _} = live!(s)
        if session, do: change!(ref, %{started_by_session_id: session.id})
        assert {ref, shell_row(ref)[:starter_name]} == {ref, name}
      end

      {far, _} = live!(s)
      by = %{"peer" => "annex", "agent" => "Mira", "session_id" => pm.id, "domain" => "work"}
      change!(far, %{started_by_remote: by})
      assert shell_row(far).starter_name == "Mira"
      assert boss != far
    end

    defp shell_row(ref),
      do:
        OnticWeb.Live.Shell.threads()
        |> Map.values()
        |> List.flatten()
        |> Enum.find(&(&1.slug == ref))
  end

  describe "undismiss/2" do
    @describetag spec: "ontic.workers.stop"

    test "marks dismissal reversible only when no watches were cancelled, and refuses lossy undo",
         %{seeded: s} do
      {plain, plain_session} = live!(s)
      ended!(plain_session, :crashed)

      assert {:ok, %{status: "dismissed", reversible: true}} =
               Workers.dismiss(Workers.owner(), plain)

      assert {:ok, restored} = Workers.undismiss(Workers.owner(), plain)
      assert restored.stopped_at == nil
      assert rail(plain).presence == :stuck

      {watched, watched_session} = live!(s)

      {:ok, %{watch: %{id: watch_id}}} =
        Tools.call(ToolsHelpers.ctx(watched_session), "watches.create", %{
          "label" => "CI check",
          "interval_seconds" => 120
        })

      ended!(watched_session, :crashed)

      assert {:ok, %{status: "dismissed", reversible: false}} =
               Workers.dismiss(Workers.owner(), watched)

      assert %Watch{status: :cancelled, end_reason: :worker_stopped} = Repo.get!(Watch, watch_id)
      assert {:error, :irreversible} = Workers.undismiss(Workers.owner(), watched)
      assert worker!(watched).stopped_at != nil
    end

    test "restores a worker that became stuck after merging, while refusing a cleanly merged one",
         %{seeded: s} do
      merged_at = DateTime.add(DateTime.utc_now(), -300, :second)
      {ref, first} = live!(s)
      ended!(first, :finished)
      change!(ref, %{stage: :merged, merged_at: merged_at})

      # A later session crashes after the merge -> stuck-after-merge.
      later =
        worker_session!(ref, %{
          project_id: s.triage.id,
          status: :ended,
          end_reason: :crashed,
          ended_at: DateTime.utc_now()
        })

      assert Workers.for_thread(ref).state == :ended

      assert {:ok, %{status: "dismissed", reversible: true}} =
               Workers.dismiss(Workers.owner(), ref)

      assert worker!(ref).stopped_at != nil

      assert {:ok, restored} = Workers.undismiss(Workers.owner(), ref)
      assert restored.stopped_at == nil
      assert Workers.for_thread(ref).state == :ended

      # Cleanly merged worker (no crash since merge) refuses undismiss.
      ended!(later, :finished)
      change!(ref, %{stopped_at: DateTime.utc_now()})
      assert {:error, :moved} = Workers.undismiss(Workers.owner(), ref)
    end
  end
end
