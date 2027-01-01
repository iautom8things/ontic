defmodule Ontic.Pending.OverTest do
  # A note leaves once what it tells is over, and stays while it is not.
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  alias Ontic.{Ledger, Pending, ToolsHelpers}
  alias Ontic.Pending.Over
  alias Ontic.Runtime.Inbox

  defp note!(refs) do
    {:ok, {_change, item}} =
      Ledger.transact({:system, :test}, "A note", fn _change ->
        {:ok, Pending.open!({:system, :test}, %{kind: :report, summary: "A note", refs: refs})}
      end)

    item.id
  end

  defp open?(id), do: Pending.get(id).status == :open

  @tag spec: "ontic.attention.note_over"
  test "a disk, a quota and a start are over at their own time" do
    now = DateTime.utc_now()
    reset = DateTime.add(now, 600)
    low = note!(%{"about" => "low_disk", "disk" => "/data"})
    well = note!(%{"about" => "low_disk", "disk" => "/other", "over" => true})
    paused = note!(%{"about" => "copies_paused"})
    goes_on = note!(%{"about" => "copies_paused", "over" => true})
    quota = note!(%{"about" => "quota", "reset_at" => DateTime.to_iso8601(reset)})
    storm = note!(%{"about" => "restart_storm"})
    database = note!(%{"about" => "database_started"})
    made = note!(%{"agent_id" => Ecto.UUID.generate()})
    guess = note!(%{"about" => "waits", "thread" => "chat:" <> Ecto.UUID.generate()})

    assert Over.settle(now) == 3
    refute open?(well) or open?(goes_on) or open?(guess)

    assert Over.settle(DateTime.add(now, 700)) == 1
    refute open?(quota)

    assert Over.settle(DateTime.add(now, 25, :hour)) == 2
    refute open?(storm) or open?(database)

    assert open?(low) and open?(paused) and open?(made)
    assert Over.settle(DateTime.add(now, 25, :hour)) == 0
  end

  @tag spec: "ontic.attention.note_over"
  test "an answer that nobody could take is over once a thread has it" do
    %{pm: pm} = ToolsHelpers.seed!()
    session = ToolsHelpers.session!(pm)
    :ok = Pending.undelivered("m-1", "Nobody could take it.", session.id)
    :ok = Pending.undelivered("m-2", "Nobody could take this one.", session.id)
    message = %{message_id: "m-1", by: :system, text: "The answer.", from: %{via: "helpers"}}
    {:ok, _row} = Inbox.put(session.id, message)

    assert Over.settle(DateTime.utc_now()) == 1
    assert [] = Pending.open_for(:report, "message_id", "m-1")
    assert [_still_open] = Pending.open_for(:report, "message_id", "m-2")
  end
end
