defmodule Ontic.Ops.RestartedTest do
  # A stop in order, the start after it, and how long Home says that Ontic catches up.
  # async: false -- mcpd's poller and the store of the ticket boards are global
  use Ontic.DataCase, async: false

  @moduletag :attention
  @moduletag spec: "ontic.attention.restarted"

  alias Ontic.Attention.Store
  alias Ontic.Ops.{Quiet, Restarted}
  alias Ontic.PrWatcher.Watch

  setup do
    Ontic.TestTmp.own_root!(:state)
    Ontic.TestEnv.put(Ontic.Runtime.Recovery, ready: true)
    Store.reset()
    on_exit(&Store.reset/0)
    Store.put(:bw, {:ok, []}, DateTime.utc_now())
    :ok
  end

  # Ontic as it starts.
  defp start!, do: Restarted.start_link(callers: [self()])

  defp look!(pid) do
    ref = Process.monitor(pid)
    send(pid, :look)
    assert_receive {:DOWN, ^ref, _, _, :normal}
    :ok
  end

  defp watch!(fields) do
    now = DateTime.utc_now()

    Repo.insert!(
      struct!(
        %Watch{
          repo_slug: "harbor/pine",
          pr_number: 7,
          domain: :work,
          target_kind: :agent,
          target_ref: Ecto.UUID.generate(),
          expires_at: DateTime.add(now, 3600)
        },
        fields
      )
    )
  end

  test "after a stop in order it says so once, until every source was read" do
    assert :ok = Restarted.stopped()
    assert {:ok, pid} = start!()
    assert %DateTime{} = since = Restarted.at()

    # A pull request that nobody read since holds it, and its next good check ends it.
    watch = watch!(last_succeeded_at: DateTime.add(since, -60))
    refute Restarted.over?(since, DateTime.utc_now())
    watch |> Ecto.Changeset.change(last_succeeded_at: DateTime.utc_now()) |> Repo.update!()

    Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Attention.topic())
    look!(pid)
    assert Restarted.at() == nil
    assert_receive {:attention, :changed}

    # The mark counted for that start alone, so a crash after it is a crash.
    assert start!() == :ignore
    assert Restarted.at() == nil
  end

  test "it ends after ten minutes, also when a source still fails" do
    now = DateTime.utc_now()
    Store.put(:bw, {:error, "It did not answer."}, now)
    refute Restarted.over?(now, DateTime.add(now, 9, :minute))
    assert Restarted.over?(now, DateTime.add(now, 10, :minute))
  end

  test "a crash and an update say nothing" do
    assert start!() == :ignore

    File.touch!(Quiet.drain_file())
    assert :ok = Restarted.stopped()
    File.rm!(Quiet.drain_file())
    assert start!() == :ignore
    assert Restarted.at() == nil
  end

  test "a mark that cannot be written holds up no stop" do
    File.rm_rf!(Ontic.Paths.state_dir())
    assert :ok = Restarted.stopped()
    assert Restarted.take() == nil
  end
end
