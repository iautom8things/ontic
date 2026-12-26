defmodule Ontic.Updates.MachineTest do
  use Ontic.DataCase, async: true

  import Ontic.RuntimeCase, only: [eventually: 1]

  alias Ontic.{Attention, UpdaterStub}
  alias Ontic.Updates.{Machine, Updater}

  @moduletag :ops
  @moduletag spec: "ontic.web.shell.req.machine_updates"

  test "a machine without an updater says nothing" do
    assert {:error, :no_updater} = Updater.status()
    assert Machine.status() == nil
  end

  test "it reads the updater, and drops the words of a good update and a build to go back to that is newer" do
    UpdaterStub.install!(%{back: %{version: "0.2.51", commit: "c"}})
    assert eventually(fn -> Machine.status() != nil end)
    status = Machine.status()

    assert %{runs: %{version: "0.2.50"}, back: nil, automatic: :on, work: nil, waiting: nil} =
             status

    assert status.last == %{ok: true, at: ~U[2026-12-20 09:12:00Z], text: nil}
    assert {:error, :unreadable} = Updater.parse(%{"runs" => "x"})
  end

  test "only what is known passes, since another machine can send it" do
    waiting = %{
      "why" => "approval",
      "commit" => UpdaterStub.commit(),
      "files" => ["a", 1],
      "compare" => "javascript:alert(1)"
    }

    json = %{"runs" => %{"commit" => "b"}, "automatic" => "x", "work" => 1, "waiting" => waiting}
    assert {:ok, status} = Updater.parse(json)
    assert %{automatic: :off, work: nil, waiting: %{files: ["a"], compare: nil}} = status
    assert {:ok, %{waiting: nil}} = Updater.parse(put_in(json["waiting"]["commit"], "--help"))
  end

  test "an action is one word to the updater, and what it says next goes out at once" do
    Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Updates.topic())
    dir = UpdaterStub.install!()
    assert_receive {:machine_update, %{work: nil}}, 2_000
    UpdaterStub.says!(dir, "now", %{work: "waiting"})
    assert {:ok, %{work: :waiting}} = Machine.run(:now)
    assert_receive {:machine_update, %{work: :waiting}}
    assert {:ok, _} = Machine.run({:pause, 24})
    assert UpdaterStub.asked(dir) == ["now", "pause 24"]

    UpdaterStub.refuses!(dir, "ontic-ship: there is no release to go back to\n")
    assert {:error, "ontic-ship: there is no release to go back to"} = Machine.run(:back)
  end

  test "an approval holds only for the commit that waits now" do
    dir = UpdaterStub.install!(UpdaterStub.approval())
    assert {:error, :changed} = Machine.run({:approve, String.duplicate("d", 40)})
    assert UpdaterStub.asked(dir) == []
    UpdaterStub.says!(dir, "approve", %{work: "waiting"})
    assert {:ok, %{waiting: nil}} = Machine.run({:approve, UpdaterStub.commit()})
    assert UpdaterStub.asked(dir) == ["approve " <> UpdaterStub.commit()]
  end

  @tag spec: "ontic.attention.machine_updates"
  test "Home gets a row for an approval and for a failure, until each is settled" do
    dir = UpdaterStub.install!(Map.merge(UpdaterStub.approval(), UpdaterStub.failure()))
    assert eventually(fn -> Machine.status() != nil end)

    kinds = fn -> for row <- Attention.state().rows, do: row.kind end
    assert :update_approval in kinds.() and :update_failed in kinds.()

    UpdaterStub.says!(dir, "approve", UpdaterStub.failure())
    assert {:ok, _} = Machine.run({:approve, UpdaterStub.commit()})
    refute :update_approval in kinds.()

    row = Enum.find(Attention.state().rows, &(&1.kind == :update_failed))
    assert row.data.update.last.text =~ "0.2.50 runs again"
    assert {:ok, _} = Attention.ack(row)
    refute :update_failed in kinds.()

    # A later failure is news again.
    UpdaterStub.says!(dir, "now", put_in(UpdaterStub.failure().last.at, "2026-12-21T09:14:00Z"))
    assert {:ok, _} = Machine.run(:now)
    assert :update_failed in kinds.()
  end
end
