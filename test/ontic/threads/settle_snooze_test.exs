defmodule Ontic.Threads.SettleSnoozeTest do
  # T3C: Settle and Snooze are two times on a thread. Presence tucks the
  # row away while nothing needs the owner there, a message brings a settled
  # thread back, SnoozeWake brings a snoozed one back at its time, and a
  # worktree thread settles when its watched PR merges.
  use Ontic.RuntimeCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :runtime

  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{Agents, Ledger, PrWatcher, Repo, Threads}
  alias Ontic.Agents.Presence
  alias Ontic.Holds.Hold
  alias Ontic.Jobs.SnoozeWake
  alias Ontic.PrWatcher.Watch
  alias Ontic.Runtime.Records
  alias Ontic.Threads.Thread

  setup %{seeded: s} do
    Phoenix.PubSub.subscribe(Ontic.PubSub, Presence.topic())
    {:ok, thread} = Threads.create(s.triage, %{title: "Fix login"}, by: :owner)
    %{thread: thread}
  end

  defp listed?(thread),
    do: Enum.any?(Presence.threads(Agents.list()), &(&1.key == {:thread, thread.id}))

  defp hold!(agent, session) do
    {:ok, {_change, hold}} =
      Ledger.transact({:system, :test}, "A hold", fn _change ->
        {:ok,
         Repo.insert!(%Hold{
           n: 9901,
           ref: "h-9901",
           kind: :ask,
           tool: "Bash",
           target: "mix test",
           payload: %{},
           status: :pending,
           agent_id: agent.id,
           session_id: session.id
         })}
      end)

    hold
  end

  @tag spec: "ontic.web.threads.req.settle_snooze"
  test "a hold or a stuck end always shows a tucked thread", %{seeded: s, thread: thread} do
    {:ok, _settled} = Threads.settle(thread)
    refute listed?(thread)

    session = session!(s.pm, %{thread_id: thread.id, status: :ended, end_reason: :crashed})
    assert listed?(thread)

    Repo.update!(Ecto.Changeset.change(session, end_reason: :ended_by_owner))
    refute listed?(thread)

    live = session!(s.pm, %{thread_id: thread.id, status: :idle})
    hold!(s.pm, live)

    assert [%{presence: :waiting}] =
             for(r <- Presence.threads(Agents.list()), r.key == {:thread, thread.id}, do: r)
  end

  @tag spec: [
         "ontic.web.threads.req.settle_snooze",
         "ontic.runtime.session.req.thread_settle_snooze"
       ]
  test "only the owner's own settle puts a stuck thread away", %{seeded: s, thread: thread} do
    ended = DateTime.add(DateTime.utc_now(), -60)

    session!(s.pm, %{
      thread_id: thread.id,
      status: :ended,
      end_reason: :crashed,
      ended_at: ended
    })

    # A merged PR's settle, then an agent's.
    {:ok, quiet} = Threads.settle_quietly(thread)
    assert quiet.settled_at
    assert listed?(thread)

    {:ok, _} = Threads.unsettle(quiet)
    ctx = Ontic.ToolsHelpers.ctx(session!(s.pm, %{project_id: s.triage.id, domain: :work}))
    args = %{"thread" => "thread:" <> thread.id}
    assert {:ok, %{settled: true}} = Ontic.Tools.call(ctx, "thread.settle", args)
    assert listed?(thread)

    {:ok, _} = Threads.settle(Repo.get!(Thread, thread.id))
    refute listed?(thread)
  end

  @tag spec: "ontic.runtime.session.req.thread_settle_snooze"
  test "a settle that is not the owner's never hides a crash, whichever is written first", %{
    seeded: s,
    thread: thread
  } do
    # The session read its end time, then the settle lands before that end is
    # written, on a chat's own end path and on Recovery's.
    for write <- [
          &Records.apply!(&1, {:status, :ended, %{end_reason: :crashed, ended_at: &2}}),
          &Records.end_row!(&1, :crashed, &2)
        ] do
      live = session!(s.pm, %{thread_id: thread.id, status: :running})
      ended_at = DateTime.utc_now()
      {:ok, _} = Threads.settle_quietly(thread)
      :ok = write.(live, ended_at)
      assert listed?(thread)

      # The end is written first.
      {:ok, _} = Threads.settle_quietly(thread)
      assert listed?(thread)

      # Their own settle, once they saw it, still puts it away.
      {:ok, _} = Threads.settle(thread)
      refute listed?(thread)
    end

    # One that ends well stays settled.
    live = session!(s.pm, %{thread_id: thread.id, status: :running})
    {:ok, _} = Threads.settle_quietly(thread)
    :ok = Records.end_row!(live, :finished, DateTime.utc_now())
    refute listed?(thread)
  end

  @tag spec: "ontic.runtime.session.req.thread_settle_snooze"
  test "snooze tucks the thread until its time and SnoozeWake brings it back", %{thread: thread} do
    key = {:thread, thread.id}
    past = DateTime.add(DateTime.utc_now(), -60)
    assert Threads.snooze(thread, past) == {:error, :past}
    refute_enqueued(worker: SnoozeWake)

    until = DateTime.add(DateTime.utc_now(), 3600)
    {:ok, snoozed} = Threads.snooze(thread, until)
    assert_receive {:thread_changed, ^key}
    assert_enqueued(worker: SnoozeWake, args: %{thread_id: thread.id}, scheduled_at: until)
    refute listed?(thread)

    # The job before its time leaves a later snooze alone.
    assert :ok = SnoozeWake.perform(%Oban.Job{args: %{"thread_id" => thread.id}})
    assert Repo.get!(Thread, thread.id).snoozed_until

    Repo.update!(Ecto.Changeset.change(snoozed, snoozed_until: past))
    assert listed?(thread)
    assert :ok = perform_job(SnoozeWake, %{thread_id: thread.id})
    assert_receive {:thread_changed, ^key}
    assert Repo.get!(Thread, thread.id).snoozed_until == nil
  end

  @tag spec: "ontic.web.shell.req.thread_pins"
  test "a pin keeps its first time through a snooze, a wake and the wake job", %{thread: thread} do
    row = fn -> Enum.find(Presence.threads(Agents.list()), &(&1.key == {:thread, thread.id})) end
    {:ok, %{pinned_at: at} = pinned} = Threads.pin(thread)

    {:ok, snoozed} = Threads.snooze(pinned, DateTime.add(DateTime.utc_now(), 3600))
    refute listed?(thread)
    assert Repo.reload!(thread).pinned_at == at
    {:ok, awake} = Threads.wake(snoozed)
    assert %{pinned?: true, pinned_at: ^at} = row.()

    {:ok, snoozed} = Threads.snooze(awake, DateTime.add(DateTime.utc_now(), 3600))
    past = DateTime.add(DateTime.utc_now(), -60)
    Repo.update!(Ecto.Changeset.change(snoozed, snoozed_until: past))
    assert :ok = perform_job(SnoozeWake, %{thread_id: thread.id})
    assert %{snoozed_until: nil, pinned_at: ^at} = Repo.reload!(thread)
    assert %{pinned?: true, pinned_at: ^at} = row.()
  end

  @tag spec: "ontic.runtime.session.req.thread_settle_snooze"
  test "a worktree thread settles when its watched PR merges and nothing waits on the owner",
       %{seeded: s} do
    {:ok, project} =
      Ontic.Projects.create(:owner, %{
        name: "Worktree Settle App",
        slug: "worktree-settle-app",
        domain: :work,
        repo_key: "northwind/worktree-settle"
      })

    {:ok, project} = Ontic.Projects.update(:owner, project, %{lead_agent_id: s.pm.id})
    {:ok, thread} = Threads.create(project, %{title: "Fix login"}, by: :owner)

    watch = %Watch{
      target_kind: :thread,
      target_ref: thread.id,
      repo_slug: "northwind/worktree-settle",
      pr_number: 7,
      details: %{"head_ref" => "fix/login"}
    }

    now = DateTime.utc_now()

    # A thread with no worktree stays as it is.
    assert PrWatcher.merged!(watch, now) == :ok
    assert Repo.get!(Thread, thread.id).settled_at == nil

    # A pending worktree does not settle.
    pending_bound =
      Repo.update!(
        Ecto.Changeset.change(thread,
          worktree: "/tmp/app-x",
          worktree_branch: "fix/login",
          worktree_state: :pending
        )
      )

    assert PrWatcher.merged!(watch, now) == :ok
    assert Repo.get!(Thread, thread.id).settled_at == nil

    bound =
      Repo.update!(Ecto.Changeset.change(pending_bound, worktree_state: :ready))

    # A watch with nil repo_slug or a different head branch fails closed and does not settle.
    assert PrWatcher.merged!(%{watch | repo_slug: nil}, now) == :ok
    assert Repo.get!(Thread, thread.id).settled_at == nil

    assert PrWatcher.merged!(%{watch | details: %{"head_ref" => "feat/other-pr"}}, now) == :ok
    assert Repo.get!(Thread, thread.id).settled_at == nil

    live = session!(s.pm, %{thread_id: bound.id, status: :idle})
    hold = hold!(s.pm, live)
    assert PrWatcher.merged!(watch, now) == :ok
    assert Repo.get!(Thread, thread.id).settled_at == nil

    {:ok, _hold} =
      Ledger.transact({:system, :test}, "Decide the hold", fn _change ->
        {:ok, Repo.update!(Ecto.Changeset.change(hold, status: :denied))}
      end)

    assert PrWatcher.merged!(watch, now) == :ok
    assert Repo.get!(Thread, thread.id).settled_at
    assert_receive {:thread_changed, {:thread, id}} when id == thread.id
    refute listed?(thread)

    # One that crashed before the merge still shows its crash.
    {:ok, _} = Threads.unsettle(Repo.get!(Thread, thread.id))
    crashed = [status: :ended, end_reason: :crashed, ended_at: DateTime.utc_now()]
    Repo.update!(Ecto.Changeset.change(live, crashed))
    assert PrWatcher.merged!(watch, now) == :ok
    assert Repo.get!(Thread, thread.id).settled_at
    assert listed?(thread)
  end
end
