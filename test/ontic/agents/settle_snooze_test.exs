defmodule Ontic.Agents.SettleSnoozeTest do
  # A chat agent's canonical chat settles, snoozes and pins as a thread does, and
  # a message, a finished turn or a hold brings it back.
  use Ontic.RuntimeCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :agents

  import Ontic.ToolsHelpers, only: [count: 1, ctx: 1, session!: 2]

  alias Ontic.{Agents, Holds, Ledger, Repo, Runtime, Threads, Tools}
  alias Ontic.Agents.{Agent, Presence}
  alias Ontic.Jobs.SnoozeWake
  alias Ontic.Runtime.{Inbox, Records}

  setup do
    {:ok, %{agent: pm}} =
      Agents.create(:owner, %{
        slug: "tuck-pm",
        name: "Tuck PM",
        kind: :chat,
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :ask,
        tools: ["outbox.*"]
      })

    Phoenix.PubSub.subscribe(Ontic.PubSub, Presence.topic())
    %{pm: pm, key: {:chat, pm.id}}
  end

  defp listed?(key), do: Enum.any?(Presence.threads(Agents.list()), &(&1.key == key))
  defp tucked(key), do: Enum.find(Presence.tucked(), &(&1.key == key))
  defp soon, do: DateTime.add(DateTime.utc_now(), 3600)

  @tag spec: "ontic.runtime.session.req.chat_settle_snooze"
  test "settle and snooze take the row out of the lists, each ending the other",
       %{pm: pm, key: key} do
    assert listed?(key)
    before = Presence.tucked_counts()

    {:ok, settled} = Agents.settle(pm)
    assert_receive {:thread_changed, ^key}
    refute listed?(key)
    assert %{tuck: :settled, slug: "tuck-pm", snoozed_until: nil} = tucked(key)
    assert Presence.tucked_counts().settled_count == before.settled_count + 1

    until = %{soon() | microsecond: {0, 0}}
    {:ok, snoozed} = Agents.snooze(settled, until)
    refute listed?(key)
    assert %{tuck: :snoozed, settled_at: nil} = tucked(key)
    assert Presence.tucked_counts() == %{before | snoozed_count: before.snoozed_count + 1}

    {:ok, _awake} = Agents.unsnooze(snoozed)
    assert listed?(key)
    assert tucked(key) == nil

    {:ok, settled} = Agents.settle(pm)
    {:ok, %{settled_at: nil} = back} = Agents.unsettle(settled)
    assert listed?(key)

    changes = count(Ledger.Change)
    assert {:ok, _same} = Agents.unsettle(back)
    assert count(Ledger.Change) == changes
  end

  @tag spec: "ontic.runtime.session.req.chat_settle_snooze"
  test "plain, a template and a past time are refused", %{pm: pm} do
    plain = Agents.get("plain")
    assert Agents.settle(plain) == {:error, :not_tuckable}
    assert Agents.snooze(plain, soon()) == {:error, :not_tuckable}
    assert Agents.settle(Agents.get("worker")) == {:error, :not_tuckable}
    refute Agents.tucked?(%{plain | settled_at: DateTime.utc_now()}, :off, DateTime.utc_now())

    assert Agents.snooze(pm, DateTime.add(DateTime.utc_now(), -60)) == {:error, :past}
    refute_enqueued(worker: SnoozeWake)
  end

  @tag spec: "ontic.runtime.session.req.chat_settle_snooze"
  test "a second settle keeps the first time and records nothing", %{pm: pm, key: key} do
    {:ok, first} = Agents.settle(pm)
    flush()
    changes = count(Ledger.Change)

    # Both the fresh row and the copy from before the first settle.
    for copy <- [first, pm] do
      assert {:ok, %{settled_at: at}} = Agents.settle(copy)
      assert at == first.settled_at
    end

    assert count(Ledger.Change) == changes
    refute_received {:thread_changed, ^key}
  end

  @tag spec: ["ontic.runtime.session.req.chat_settle_snooze", "ontic.web.shell.req.thread_pins"]
  test "a pin shows on the row, keeps its first time and outlasts a settle", %{pm: pm, key: key} do
    row = fn -> Enum.find(Presence.threads(Agents.list()), &(&1.key == key)) end
    assert %{pinned?: false} = row.()

    {:ok, pinned} = Agents.pin(pm)
    assert_receive {:thread_changed, ^key}
    assert %{pinned?: true} = row.()

    changes = count(Ledger.Change)
    assert {:ok, %{pinned_at: at}} = Agents.pin(pm)
    assert at == pinned.pinned_at
    assert count(Ledger.Change) == changes

    # A pin brings nothing back, and a chat that comes back is still pinned.
    {:ok, settled} = Agents.settle(pinned)
    refute listed?(key)
    assert %{tuck: :settled, pinned?: true} = tucked(key)
    {:ok, _pinned} = Agents.pin(settled)
    refute listed?(key)
    {:ok, back} = Agents.unsettle(settled)
    assert %{pinned?: true} = row.()

    # Nor does a snooze take it, whether they wake the chat or its time comes.
    {:ok, snoozed} = Agents.snooze(back, soon())
    assert %{tuck: :snoozed, pinned?: true} = tucked(key)
    {:ok, back} = Agents.unsnooze(snoozed)
    assert %{pinned?: true, pinned_at: ^at} = row.()
    {:ok, _snoozed} = Agents.snooze(back, soon())
    assert :ok = Agents.wake_due(pm.id, DateTime.add(soon(), 60))
    assert %{pinned?: true, pinned_at: ^at} = row.()

    {:ok, %{pinned_at: nil}} = Agents.unpin(back)
    assert %{pinned?: false} = row.()
  end

  @tag spec: "ontic.runtime.session.req.chat_settle_snooze"
  test "eligibility is read from the row, not from the caller's copy", %{pm: pm} do
    plain = Agents.get("plain")

    calls = [
      &Agents.settle/1,
      &Agents.unsettle/1,
      &Agents.snooze(&1, soon()),
      &Agents.unsnooze/1,
      &Agents.pin/1,
      &Agents.unpin/1
    ]

    {:ok, _archived} = Agents.archive(:owner, pm)
    assert Agents.tuckable?(pm)
    changes = count(Ledger.Change)

    for agent <- [pm, plain, Agents.get("worker"), %{plain | slug: "tuck-pm"}], call <- calls do
      assert call.(agent) == {:error, :not_tuckable}
    end

    assert count(Ledger.Change) == changes
    assert %{settled_at: nil, snoozed_until: nil, pinned_at: nil} = Repo.reload!(pm)
    refute_enqueued(worker: SnoozeWake)

    # The other way round: a copy from while it was archived.
    archived = Repo.reload!(pm)
    {:ok, _restored} = Agents.unarchive(:owner, pm)
    assert {:ok, %{settled_at: %DateTime{}}} = Agents.settle(archived)
  end

  @tag spec: "ontic.runtime.session.req.chat_settle_snooze"
  test "a message queued while Recovery still runs brings the chat back", %{pm: pm} do
    Ontic.TestEnv.put(Ontic.Runtime.Recovery, ready: false)
    from = %{session_id: Ecto.UUID.generate(), via: "messages.send"}

    # No process holds these sessions, so each message only joins the inbox:
    # mid turn, idle with its turn still open, and a peer's.
    running = session!(pm, %{status: :running})
    assert_queued(pm, fn -> :ok = Runtime.send_system(running.id, "one", "deploy") end)

    Repo.update!(Ecto.Changeset.change(running, status: :idle))
    assert_queued(pm, fn -> :ok = Runtime.send_system(running.id, "two", "deploy") end)

    assert_queued(pm, fn ->
      {:ok, :queued} = Runtime.send_peer(running.id, "three", from, report_delivery: true)
    end)

    {:ok, thread} = Threads.create_standalone(%{agent: pm}, by: :owner)
    in_thread = session!(pm, %{thread_id: thread.id, status: :running})
    {:ok, _settled} = Agents.settle(pm)
    :ok = Runtime.send_system(in_thread.id, "elsewhere", "deploy")
    assert Repo.reload!(pm).settled_at
  end

  defp assert_queued(pm, send) do
    {:ok, _settled} = Agents.settle(pm)
    waiting = count(Ontic.Runtime.Inbox.Row)
    send.()
    assert count(Ontic.Runtime.Inbox.Row) == waiting + 1
    assert Repo.reload!(pm).settled_at == nil
  end

  @tag spec: "ontic.runtime.session.req.chat_settle_snooze"
  test "a message queued in a transaction wakes the chat once it commits", %{pm: pm, key: key} do
    session = session!(pm, %{status: :idle})
    {:ok, _settled} = Agents.settle(pm)
    flush()

    assert {:error, :no} =
             Repo.transaction(fn ->
               {:ok, _row} = Inbox.system(session.id, "lost", "recovery")
               Repo.rollback(:no)
             end)

    assert Inbox.waiting(session.id) == []
    assert Repo.reload!(pm).settled_at
    refute_received {:thread_changed, ^key}

    assert {:ok, _row} =
             Repo.transaction(fn ->
               {:ok, row} = Inbox.system(session.id, "kept", "recovery")
               refute_received {:thread_changed, ^key}
               row
             end)

    assert_received {:thread_changed, ^key}
    assert [_kept] = Inbox.waiting(session.id)
    assert Repo.reload!(pm).settled_at == nil
  end

  @tag spec: "ontic.runtime.session.req.chat_settle_snooze"
  test "a chat woken by someone else mid-wake never costs the queued message", %{pm: pm} do
    session = session!(pm, %{status: :idle})
    {:ok, settled} = Agents.settle(pm)
    wake_after_next_read!(settled)

    assert {:ok, _row} =
             Repo.transaction(fn ->
               {:ok, row} = Inbox.system(session.id, "kept", "recovery")
               row
             end)

    assert_received :woken_elsewhere
    assert [_kept] = Inbox.waiting(session.id)
    assert Repo.reload!(pm).settled_at == nil
  end

  # Wakes the chat right after the next read that looks for a tucked agent,
  # before that reader takes its lock. The query event runs in the reader.
  defp wake_after_next_read!(agent) do
    test = self()
    id = {__MODULE__, test}

    :telemetry.attach(
      id,
      [:ontic, :repo, :query],
      fn _event, _measures, meta, _config ->
        if self() == test and meta.query =~ "SELECT" and meta.query =~ ~s("settled_at" IS NULL) do
          :telemetry.detach(id)
          {:ok, _awake} = Agents.unsettle(agent)
          send(test, :woken_elsewhere)
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  @tag spec: "ontic.runtime.session.req.chat_settle_snooze"
  test "a draft that waits for sign-off brings the chat back", %{pm: pm, key: key} do
    session = session!(pm, %{status: :idle})
    {:ok, _settled} = Agents.settle(pm)

    assert {:ok, %{hold: _ref}} =
             Tools.call(ctx(session), "outbox.draft", %{
               "kind" => "slack_reply",
               "to" => "C0CASETRIAGE",
               "thread_ts" => "1764838800.000100",
               "to_label" => "the #support-triage thread",
               "body" => "On it."
             })

    assert Repo.reload!(pm).settled_at == nil
    assert listed?(key)
  end

  @tag spec: "ontic.runtime.session.req.chat_settle_snooze"
  test "a running turn, a stuck end or a hold shows a settled chat", %{pm: pm, key: key} do
    {:ok, _settled} = Agents.settle(pm)
    session = session!(pm, %{status: :running})
    assert listed?(key)
    assert tucked(key) == nil

    session = Repo.update!(Ecto.Changeset.change(session, status: :idle))
    refute listed?(key)

    session =
      Repo.update!(Ecto.Changeset.change(session, status: :ended, end_reason: :crashed))

    assert listed?(key)

    session = Repo.update!(Ecto.Changeset.change(session, end_reason: :finished))
    refute listed?(key)

    ask_hold!(session, 9911)
    assert listed?(key)
    assert tucked(key) == nil
  end

  @tag spec: "ontic.runtime.session.req.chat_settle_snooze"
  test "only the owner's own settle puts a stuck chat away", %{pm: pm, key: key} do
    ended = DateTime.add(DateTime.utc_now(), -60)
    session!(pm, %{status: :ended, end_reason: :crashed, ended_at: ended})

    {:ok, quiet} = Agents.settle(pm, {:system, :test})
    assert quiet.settled_at
    assert listed?(key)

    {:ok, back} = Agents.unsettle(quiet)
    {:ok, _} = Agents.settle(back)
    refute listed?(key)
  end

  @tag spec: "ontic.runtime.session.req.chat_settle_snooze"
  test "SnoozeWake wakes the chat at its time and leaves a later snooze alone",
       %{pm: pm, key: key} do
    until = soon()
    {:ok, snoozed} = Agents.snooze(pm, until)
    assert_receive {:thread_changed, ^key}
    assert_enqueued(worker: SnoozeWake, args: %{agent_id: pm.id}, scheduled_at: until)

    # A second snooze moves the one job, and never a thread's.
    {:ok, thread} = Threads.create_standalone(%{agent: pm}, by: :owner)
    {:ok, _thread} = Threads.snooze(thread, until)
    later = DateTime.add(until, 3600)
    {:ok, snoozed} = Agents.snooze(snoozed, later)
    assert [_one] = all_enqueued(worker: SnoozeWake, args: %{agent_id: pm.id})
    assert_enqueued(worker: SnoozeWake, args: %{agent_id: pm.id}, scheduled_at: later)
    assert_enqueued(worker: SnoozeWake, args: %{thread_id: thread.id}, scheduled_at: until)

    assert :ok = perform_job(SnoozeWake, %{agent_id: pm.id})
    assert Repo.reload!(snoozed).snoozed_until

    past!(snoozed)
    assert listed?(key)
    flush()
    assert :ok = perform_job(SnoozeWake, %{agent_id: pm.id})
    assert_receive {:thread_changed, ^key}
    assert Repo.reload!(snoozed).snoozed_until == nil
    assert :ok = perform_job(SnoozeWake, %{agent_id: Ecto.UUID.generate()})
  end

  @tag spec: "ontic.runtime.session.req.chat_settle_snooze"
  test "a lost wake job comes back, but not for an archived agent", %{pm: pm} do
    {:ok, snoozed} = Agents.snooze(pm, soon())
    assert pm.id not in SnoozeWake.reconcile_boot().inserted

    Repo.delete_all(Oban.Job)
    assert pm.id in SnoozeWake.reconcile_boot().inserted
    assert_enqueued(worker: SnoozeWake, args: %{agent_id: pm.id})

    Repo.delete_all(Oban.Job)
    {:ok, _archived} = Agents.archive(:owner, snoozed)
    assert pm.id not in SnoozeWake.reconcile_boot().inserted
  end

  @tag spec: "ontic.runtime.session.req.chat_settle_snooze"
  test "a message into the live session brings the chat back", %{pm: pm, key: key} do
    id = start!(pm)

    for tuck <- [&Agents.settle/1, &Agents.snooze(&1, soon())] do
      {:ok, _tucked} = tuck.(pm)
      flush()
      say!(id, Ecto.UUID.generate(), "hello")
      assert_receive {:thread_changed, ^key}
      assert %{settled_at: nil, snoozed_until: nil} = Repo.reload!(pm)
      await_status(id, :idle)
    end
  end

  @tag spec: "ontic.runtime.session.req.chat_settle_snooze"
  test "a finished turn brings the chat back, a project thread's does not", %{pm: pm} do
    {:ok, thread} = Threads.create_standalone(%{agent: pm}, by: :owner)

    end_turn = fn session ->
      turn = %{seq: 1, stop_reason: "end_turn", ended_at: DateTime.utc_now(), usage: %{}}
      Records.apply!(session, {:turn_ended, turn})
    end

    {:ok, _settled} = Agents.settle(pm)
    end_turn.(session!(pm, %{thread_id: thread.id}))
    assert Repo.reload!(pm).settled_at

    end_turn.(session!(pm, %{}))
    assert Repo.reload!(pm).settled_at == nil
  end

  @tag spec: "ontic.runtime.session.req.chat_settle_snooze"
  test "a hold on the chat or on its helper brings it back for good", %{pm: pm, key: key} do
    session = session!(pm, %{status: :idle})
    helper = session!(Agents.get("helper"), %{kind: :helper, parent_session_id: session.id})

    for {row, n} <- [{session, 1}, {helper, 2}] do
      {:ok, _snoozed} = Agents.snooze(pm, soon())

      call = %{
        tool: "Bash",
        command: "ls",
        input: %{"command" => "ls"},
        tool_use_id: "t#{n}",
        cwd: "/tmp"
      }

      asked = %{agent_id: row.agent_id, session_id: row.id, project_id: row.project_id}
      {:ok, _hold} = Holds.open_ask(asked, call, "r#{n}", ~w(allow_once deny), nil)
      assert listed?(key)
      assert Repo.reload!(pm).snoozed_until == nil
    end
  end

  @tag spec: "ontic.tools.status_threads"
  test "status.threads reads a settled chat as settled", %{pm: pm} do
    {:ok, _settled} = Agents.settle(pm)
    caller = ctx(session!(Agents.get("chief-of-staff"), %{}))

    found = fn status ->
      {:ok, %{threads: rows}} =
        Tools.call(caller, "status.threads", %{"status" => status, "q" => "tuck"})

      Enum.map(rows, &{&1.to, &1.settled})
    end

    assert found.("active") == []
    assert found.("settled") == [{"tuck-pm", true}]
  end

  defp past!(%Agent{} = agent) do
    {:ok, _} =
      Ledger.transact({:system, :test}, "Time passes", fn _change ->
        agent
        |> Repo.reload!()
        |> Ecto.Changeset.change(snoozed_until: DateTime.add(DateTime.utc_now(), -60))
        |> Repo.update()
      end)
  end

  defp flush do
    receive do
      {:thread_changed, _key} -> flush()
    after
      0 -> :ok
    end
  end
end
