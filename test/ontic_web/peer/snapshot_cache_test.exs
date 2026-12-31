defmodule OnticWeb.Peer.SnapshotCacheTest do
  # One build for the readers of one moment, and none from before a change.
  use Ontic.DataCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.access.req.peer_snapshot_reads"

  alias Ontic.Attention
  alias OnticWeb.Peer.SnapshotCache

  setup do
    name = :"snapshots-#{System.unique_integer([:positive])}"
    Ontic.TestEnv.put(SnapshotCache, name: name)
    pid = start_supervised!({SnapshotCache, name: name, callers: [self()]})
    {:ok, cache: pid}
  end

  # A reader whose build waits for a word.
  defp reader(key, value) do
    test = self()

    Task.async(fn ->
      SnapshotCache.fetch(key, fn ->
        send(test, {:building, self(), value})

        receive do
          :done -> value
        end
      end)
    end)
  end

  test "readers of one moment share a build, and each key has its own", %{cache: cache} do
    one = reader(:work, 1)
    assert_receive {:building, builder, 1}
    two = reader(:work, 2)
    other = reader(:personal, 3)
    assert_receive {:building, other_builder, 3}
    _ = :sys.get_state(cache)
    refute_received {:building, _pid, 2}

    send(builder, :done)
    send(other_builder, :done)
    assert {Task.await(one), Task.await(two), Task.await(other)} == {1, 1, 3}
    assert SnapshotCache.fetch(:work, fn -> 4 end) == 1
  end

  test "after a change nobody gets what was built before it", %{cache: cache} do
    old = reader(:work, 1)
    assert_receive {:building, old_builder, 1}
    Attention.broadcast()
    _ = :sys.get_state(cache)

    # The build that began before the change goes on, but only for who asked before it.
    new = reader(:work, 2)
    assert_receive {:building, new_builder, 2}
    send(new_builder, :done)
    assert Task.await(new) == 2
    send(old_builder, :done)
    assert Task.await(old) == 1
    assert SnapshotCache.fetch(:work, fn -> 3 end) == 2

    Attention.broadcast()
    _ = :sys.get_state(cache)
    assert SnapshotCache.fetch(:work, fn -> 3 end) == 3
  end

  test "a worker's step, a poll and a flow's tool make it build again, and the load does not", %{
    cache: cache
  } do
    assert SnapshotCache.fetch(:work, fn -> 0 end) == 0
    send(cache, {:host_load_changed, %{}})
    _ = :sys.get_state(cache)
    assert SnapshotCache.fetch(:work, fn -> 1 end) == 0

    steps = [
      {:workers, :activity, "chk-1"},
      {:pr_watch_polled, "acme", nil},
      {:flow_activity, "f"}
    ]

    for {step, n} <- Enum.with_index(steps, 1) do
      send(cache, step)
      _ = :sys.get_state(cache)
      assert SnapshotCache.fetch(:work, fn -> n end) == n
    end
  end

  test "an entry that is over is built once, also for two readers", %{cache: cache} do
    assert SnapshotCache.fetch(:work, fn -> 1 end) == 1
    # As two minutes later.
    :sys.replace_state(cache, fn state ->
      update_in(state.kept[:work], fn {number, until, value} ->
        {number, until - 120_000, value}
      end)
    end)

    one = reader(:work, 2)
    assert_receive {:building, builder, 2}
    two = reader(:work, 3)
    _ = :sys.get_state(cache)
    refute_received {:building, _pid, 3}
    send(builder, :done)
    assert {Task.await(one), Task.await(two)} == {2, 2}
    assert Process.alive?(cache)
  end

  test "when a build fails, the next one builds", %{cache: cache} do
    test = self()

    first =
      Task.async(fn ->
        try do
          SnapshotCache.fetch(:work, fn ->
            send(test, {:building, self(), 1})

            receive do
              :done -> raise "the database went away"
            end
          end)
        rescue
          error -> Exception.message(error)
        end
      end)

    assert_receive {:building, builder, 1}
    second = reader(:work, 2)
    _ = :sys.get_state(cache)
    send(builder, :done)
    assert Task.await(first) == "the database went away"
    assert_receive {:building, builder, 2}
    send(builder, :done)
    assert Task.await(second) == 2
  end

  test "when the one that builds goes away, the next one builds", %{cache: cache} do
    {:ok, first} =
      Task.start(fn -> SnapshotCache.fetch(:work, fn -> Process.exit(self(), :kill) end) end)

    ref = Process.monitor(first)
    assert_receive {:DOWN, ^ref, :process, ^first, _why}
    _ = :sys.get_state(cache)
    assert SnapshotCache.fetch(:work, fn -> 2 end) == 2
  end
end
