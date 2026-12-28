Code.require_file("../workers/helpers.exs", __DIR__)

defmodule Ontic.Holds.SnoozeTest do
  # A question the owner snoozed is out of every list and count until its time.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :holds
  @moduletag spec: "ontic.web.shell.req.snooze_waiting"

  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2]

  alias Ontic.{Attention, Holds, Ledger, Repo, Workers}
  alias Ontic.Agents.Presence
  alias Ontic.Holds.{Hold, Relay}
  alias Ontic.Jobs.SnoozeWake
  alias Ontic.WorkersHelpers, as: Helpers

  setup do
    session = session!(seed!().pm, %{status: :waiting})
    row = %{agent_id: session.agent_id, session_id: session.id, project_id: nil, turn: 1}
    {:ok, session: session, row: row, key: Presence.key(session)}
  end

  defp decision!(row, topic) do
    ask = %{topic: topic, question: "Now?", options: [%{"label" => "Yes"}, %{"label" => "No"}]}
    {:ok, hold} = Holds.open_decision_ask(row, ask)
    hold
  end

  defp soon, do: DateTime.add(DateTime.utc_now(), 1800)

  # As if the time had come.
  defp due!(hold) do
    past = DateTime.add(DateTime.utc_now(), -1)

    {:ok, _} =
      Ledger.transact({:system, :test}, "Its time is over", fn _change ->
        {:ok,
         hold |> Repo.reload!() |> Ecto.Changeset.change(snoozed_until: past) |> Repo.update!()}
      end)
  end

  defp listed do
    state = Attention.state(cards: [], agents: false, fleet: false)
    refs = fn rows -> for %{data: %{hold: %{ref: ref}}} <- rows, do: ref end
    {refs.(state.rows), refs.(state.snoozed), state.count}
  end

  test "it leaves the lists and counts, and comes back when its time is over", c do
    [one, two] = for topic <- ["Rounding", "Refunds"], do: decision!(c.row, topic)
    {_rows, [], before} = listed()
    assert Presence.waiting(c.key) == 2

    assert {:ok, 1} = Holds.snooze(:owner, [one.ref], soon())
    assert Presence.waiting(c.key) == 1
    assert {rows, [snoozed], count} = listed()
    assert {snoozed, count} == {one.ref, before - 1}
    assert two.ref in rows and one.ref not in rows
    assert Presence.of(c.session, 1) == :waiting

    # With nothing else open the turn reads as the one it is.
    assert {:ok, 1} = Holds.snooze(:owner, [two.ref], soon())
    assert Presence.waiting(c.key) == 0
    assert Presence.of(c.session) == :working
    assert Workers.state(%Workers.Worker{status: :started}, c.session, []) == :running
    assert Holds.get(one.ref).status == :pending
    # What settles a thread or calls a swarm quiet still sees them.
    assert Presence.open?(c.key)

    due!(one)
    assert Presence.waiting(c.key) == 1
    assert Presence.of(c.session) == :waiting
    assert {rows, [_two], ^count} = listed()
    assert one.ref in rows
  end

  test "its job brings it back through the ledger, and never too early", %{row: row} do
    hold = decision!(row, "Rounding")
    {:ok, 1} = Holds.snooze(:owner, [hold.ref], soon())
    assert_enqueued(worker: SnoozeWake, args: %{hold_id: hold.id})
    before = Repo.aggregate(Ledger.Change, :count)

    assert :ok = perform_job(SnoozeWake, %{hold_id: hold.id})
    assert Hold.snoozed?(Repo.reload!(hold))
    assert Repo.aggregate(Ledger.Change, :count) == before

    due!(hold)
    assert :ok = perform_job(SnoozeWake, %{hold_id: hold.id})
    assert Repo.reload!(hold).snoozed_until == nil
    # The ledger's change is what every open page hears.
    assert Repo.aggregate(Ledger.Change, :count) > before + 1
  end

  test "a restart leaves it away, and one that ran out while Ontic was off is back", %{row: row} do
    [away, over] = for topic <- ["Rounding", "Refunds"], do: decision!(row, topic)
    {:ok, 2} = Holds.snooze(:owner, [away.ref, over.ref], soon())
    Repo.delete_all(Oban.Job)
    due!(over)

    inserted = SnoozeWake.reconcile_boot().inserted
    assert away.id in inserted and over.id in inserted
    {rows, snoozed, _count} = listed()
    assert over.ref in rows and away.ref in snoozed
    assert SnoozeWake.reconcile_boot().inserted == []
  end

  test "an answer ends it, and only the owner snoozes, for a time ahead", %{row: row} do
    hold = decision!(row, "Rounding")
    agent = {:agent, row.agent_id}
    assert {:error, :owner_only} = Holds.snooze(agent, [hold.ref], soon())
    assert {:error, :past} = Holds.snooze(:owner, [hold.ref], DateTime.utc_now())
    {:ok, 1} = Holds.snooze(:owner, [hold.ref], soon())
    assert {:error, :owner_only} = Holds.unsnooze(agent, [hold.ref])

    {:ok, _} = Holds.answer_decision(hold.ref, "Yes")
    {:ok, _} = Holds.send_answer(hold.id, DateTime.add(DateTime.utc_now(), 7))
    assert {_rows, [], _count} = listed()
    refute Hold.snoozed?(Repo.reload!(hold))
    assert {:error, :decided} = Holds.snooze(:owner, [hold.ref], soon())
    assert :ok = perform_job(SnoozeWake, %{hold_id: hold.id})
  end

  test "the index of workers says of a snoozed ask what the worker does", %{session: chat} do
    Helpers.insert_worker!(%{
      ticket_ref: "rates-1",
      title: "Fetch the rates",
      board: "rates",
      repo: "acme/rates",
      project_id: chat.project_id,
      status: :started
    })

    session = Helpers.worker_session!("rates-1", %{status: :waiting, project_id: chat.project_id})
    row = %{agent_id: session.agent_id, session_id: session.id, project_id: nil, turn: 1}
    call = %Ontic.Runtime.Gate.Call{tool: "Bash", command: "rm -rf /srv/old", cwd: "/srv"}
    {:ok, hold} = Holds.open_tool(row, call, :delete, "digest")
    waiting = fn -> Workers.index_counts(chat.project_id) end

    before = waiting.()
    {:ok, 1} = Holds.snooze(:owner, [hold.ref], soon())
    assert waiting.() != before
    due!(hold)
    assert waiting.() == before
  end

  test "no card goes out for a held call while it is snoozed", %{row: row} do
    call = %Ontic.Runtime.Gate.Call{tool: "Bash", command: "rm -rf /srv/old", cwd: "/srv"}
    {:ok, hold} = Holds.open_tool(row, call, :delete, "digest")
    later = DateTime.add(DateTime.utc_now(), 600)
    assert [%{id: id}] = Relay.due(later, true)
    assert id == hold.id
    {:ok, 1} = Holds.snooze(:owner, [hold.ref], soon())
    assert Relay.due(later, true) == []
  end
end
