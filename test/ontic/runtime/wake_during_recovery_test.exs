defmodule Ontic.Runtime.WakeDuringRecoveryTest do
  # The real Recovery process beside a message that wakes an idle agent.
  # async: false -- Recovery scans every session and marks its work for the whole VM
  use Ontic.RuntimeCase, async: false

  @moduletag :runtime
  @moduletag spec: "ontic.runtime.session.req.news_after_recovery"

  alias Ontic.{Agents, FakeHarness, Repo, Runtime, Threads}
  alias Ontic.Runtime.{Inbox, Records, Recovery}
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Watches.Deliver

  setup do
    on_exit(fn ->
      for key <- [:at_work, :cleaned, :ready], do: :persistent_term.erase({Recovery, key})
    end)
  end

  defp idle!(agent, attrs \\ %{}) do
    now = DateTime.utc_now()

    version = Agents.current_version(agent)

    row =
      Records.create!(
        Map.merge(
          %{
            agent_id: agent.id,
            agent_version_id: version.id,
            kind: :chat,
            harness: :claude,
            model: version.model,
            profile: version.profile,
            domain: :work,
            project_id: agent.project_id,
            started_at: now,
            status: :idle,
            harness_session_id: "h-idle",
            pointer: %{"id" => "h-idle"}
          },
          attrs
        )
      )

    Repo.insert!(%Turn{
      session_id: row.id,
      seq: 1,
      by: :owner,
      started_at: DateTime.add(now, -60),
      ended_at: now,
      stop_reason: "end_turn"
    })

    row
  end

  defp deliver(row, id),
    do:
      Deliver.to_session(
        row.id,
        "The worker is idle.",
        %{session_id: nil, via: "workers.notify"},
        id
      )

  # Recovery looks at the chats of threads under their lock before its cleanup, so a held
  # lock stops it there.
  defp recovery_before_cleanup!(s) do
    {:ok, thread} = Threads.create(Repo.reload!(s.triage), %{title: "Harbor plan"}, by: :owner)
    idle!(s.pm, %{thread_id: thread.id, harness_session_id: "h-other"})
    test = self()

    holder =
      Task.async(fn ->
        Runtime.with_launch_lock({:thread, thread.id}, fn ->
          send(test, :held)
          receive do: (:go_on -> :ok)
        end)
      end)

    assert_receive :held, 5_000
    Recovery.coming()
    {holder, start_supervised!(Recovery)}
  end

  test "a message before the cleanup starts its agent after it, and once", %{seeded: s, log: log} do
    row = idle!(s.pm)
    {holder, recovery} = recovery_before_cleanup!(s)
    ref = Process.monitor(recovery)

    wake = Task.async(fn -> deliver(row, "early") end)
    refute Task.yield(wake, 300)
    assert FakeHarness.starts(log) == []
    assert Inbox.message_ids(row.id) == []

    send(holder.pid, :go_on)
    assert :ok = Task.await(wake, 10_000)
    assert_receive {:DOWN, ^ref, :process, _, :normal}, 10_000

    assert eventually(fn -> Enum.any?(FakeHarness.prompts(log), &(&1["id"] == "early")) end)
    assert [%{"resume" => "h-idle"}] = FakeHarness.starts(log)
    assert Runtime.whereis(row.id)
    refute Session.ended?(Repo.reload!(row))
    Task.await(holder)
  end

  test "a message goes out when Recovery dies before its cleanup", %{seeded: s, log: log} do
    row = idle!(s.pm)
    {holder, _recovery} = recovery_before_cleanup!(s)
    wake = Task.async(fn -> deliver(row, "held") end)
    refute Task.yield(wake, 300)

    :ok = stop_supervised(Recovery)
    assert :ok = Task.await(wake, 10_000)
    assert eventually(fn -> Enum.any?(FakeHarness.prompts(log), &(&1["id"] == "held")) end)
    send(holder.pid, :go_on)
    Task.await(holder)
  end

  test "a message for an idle agent that Recovery has passed wakes it at once", ctx do
    %{seeded: s, log: log} = ctx
    row = idle!(s.pm)
    assert {row.id, :live} in Recovery.run([row], fn _ -> flunk("an idle agent woke") end)
    refute Recovery.ready?()

    from = %{session_id: nil, via: "workers.notify"}
    opts = [message_id: "late", report_delivery: true]
    assert {:ok, _} = Runtime.send_peer(row.id, "The worker is idle.", from, opts)
    assert eventually(fn -> Enum.any?(FakeHarness.prompts(log), &(&1["id"] == "late")) end)
  end

  test "a second try of Recovery leaves an agent alone that woke since the first", %{seeded: s} do
    row = idle!(s.pm)
    assert :ok = deliver(row, "between")
    pid = Runtime.whereis(row.id)
    {:ok, token} = Ontic.Tools.Tokens.issue(row.id)

    assert [{_, :live}] = Recovery.run([Repo.reload!(row)], fn _ -> flunk("it runs") end)
    assert Runtime.whereis(row.id) == pid
    assert {:ok, _} = Ontic.Tools.Tokens.session_for(token)
  end
end
