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

    assert status.last == %{ok: true, at: ~U[2026-12-20 09:12:00Z], text: nil, agents: nil}

    last = %{ok: true, at: "2026-12-20T09:12:00Z", agents: %{worked: 5, going: 4}}
    json = %{runs: %{commit: "b"}, last: last} |> Jason.encode!() |> Jason.decode!()
    assert {:ok, %{last: %{agents: %{worked: 5, going: 4}}}} = Updater.parse(json)

    assert {:ok, %{last: %{agents: nil}}} =
             Updater.parse(put_in(json["last"]["agents"]["going"], 6))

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

  test "a build that waits has its version from the updater's words" do
    said = fn text ->
      waiting = %{"why" => "ready", "text" => text}
      {:ok, status} = Updater.parse(%{"runs" => %{"commit" => "b"}, "waiting" => waiting})
      status.waiting.version
    end

    assert said.("0.2.51 is ready to install.") == "0.2.51"
    assert said.("0.2.51 is skipped: it did not start.") == "0.2.51"
    assert said.("GitHub is still building 1a2b3c4.") == nil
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

  test "an approval goes to the updater with the build they read, and is followed until it runs" do
    dir = UpdaterStub.install!(UpdaterStub.approval())
    # A newer build took the place of the one they read. The updater compares the files.
    read = String.duplicate("d", 40)
    UpdaterStub.says!(dir, "approve", Map.put(UpdaterStub.approval(), :work, "waiting"))
    assert {:ok, status} = Machine.run({:approve, read})
    assert Updater.stage(status) == :approved
    assert status.asked.commit == read
    assert UpdaterStub.asked(dir) == ["approve " <> read]

    UpdaterStub.says!(dir, "status", UpdaterStub.quiet())
    assert {:ok, status} = Machine.run({:approve, read})
    assert {Updater.stage(status), status.agents} == {:quiet, 0}
    assert Updater.next(status) == "0.2.52"

    UpdaterStub.says!(dir, "restart", UpdaterStub.quiet())
    assert {:ok, status} = Machine.run(:restart)
    assert Updater.stage(status) == :installing
    assert UpdaterStub.asked(dir) == ["approve " <> read, "restart"]

    # The server that comes up after the restart still knows it.
    UpdaterStub.says!(dir, "status", UpdaterStub.installed())
    next = start_supervised!({Machine, name: nil, background: true, callers: [self()]}, id: :next)
    Ontic.TestEnv.put(:updates_machine, next)
    assert eventually(fn -> Machine.status() != nil end)
    assert Updater.stage(Machine.status()) == :runs

    UpdaterStub.says!(dir, "status", UpdaterStub.installed(-3600))

    File.write!(
      Path.join(dir, "asked.json"),
      Jason.encode!(%{status.asked | at: DateTime.add(DateTime.utc_now(), -3600)})
    )

    old = start_supervised!({Machine, name: nil, background: true, callers: [self()]}, id: :old)
    Ontic.TestEnv.put(:updates_machine, old)
    assert eventually(fn -> Machine.status() != nil end)
    assert Machine.status().asked == nil
  end

  test "an action that was taken is no refusal when only the status after it fails" do
    dir = UpdaterStub.install!(UpdaterStub.approval())
    assert eventually(fn -> Machine.status() != nil end)
    commit = UpdaterStub.commit()
    UpdaterStub.breaks!(dir)
    assert {:ok, %{asked: %{commit: ^commit}}} = Machine.run({:approve, commit})
    assert UpdaterStub.asked(dir) == ["approve " <> commit]

    UpdaterStub.mends!(dir)
    UpdaterStub.refuses!(dir, "ontic-upgrade: Only a person asks for that.")
    assert {:error, "ontic-upgrade: Only a person" <> _} = Machine.run(:now)
  end

  test "a build that changes the files again asks again, and one that fails ends the approval" do
    dir = UpdaterStub.install!(UpdaterStub.approval())
    UpdaterStub.says!(dir, "approve", %{work: "waiting"})
    assert {:ok, _} = Machine.run({:approve, UpdaterStub.commit()})

    UpdaterStub.says!(
      dir,
      "pause",
      put_in(UpdaterStub.approval().waiting.commit, String.duplicate("e", 40))
    )

    assert {:ok, status} = Machine.run({:pause, 1})
    assert Updater.stage(status) == :ask
    assert status.asked.again

    UpdaterStub.says!(
      dir,
      "approve",
      put_in(UpdaterStub.failure().last.at, "2999-01-01T00:00:00Z")
    )

    assert {:ok, %{asked: nil}} = Machine.run({:approve, String.duplicate("e", 40)})
  end

  test "an approval that the updater refuses changes nothing, and the page gets what it says now" do
    dir = UpdaterStub.install!(UpdaterStub.approval())
    UpdaterStub.refuses!(dir, "That already runs.")
    assert {:error, "That already runs."} = Machine.run({:approve, UpdaterStub.commit()})
    assert Updater.stage(Machine.status()) == :ask
  end

  @tag spec: "ontic.attention.machine_updates"
  test "an older linked machine reads a row for an approval and a failure, Home here none" do
    dir = UpdaterStub.install!(Map.merge(UpdaterStub.approval(), UpdaterStub.failure()))
    assert eventually(fn -> Machine.status() != nil end)

    kinds = fn -> for row <- Attention.state(fleet: false).rows, do: row.kind end
    assert :update_approval in kinds.() and :update_failed in kinds.()
    refute Enum.any?(Attention.state().rows, &(&1.kind in [:update_approval, :update_failed]))

    UpdaterStub.says!(dir, "approve", Map.merge(UpdaterStub.failure(), %{work: "waiting"}))
    assert {:ok, _} = Machine.run({:approve, UpdaterStub.commit()})
    refute :update_approval in kinds.()

    row = Enum.find(Attention.state(fleet: false).rows, &(&1.kind == :update_failed))
    assert row.data.update.last.text =~ "0.2.50 runs again"
    assert {:ok, _} = Attention.ack(row)
    refute :update_failed in kinds.()

    # A later failure is news again.
    UpdaterStub.says!(dir, "now", put_in(UpdaterStub.failure().last.at, "2026-12-21T09:14:00Z"))
    assert {:ok, _} = Machine.run(:now)
    assert :update_failed in kinds.()
  end
end
