defmodule OnticWeb.ShellCacheTest do
  use Ontic.DataCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.web.shell.req.live_rail"

  alias OnticWeb.ShellCache

  defp count_repo_queries(fun) do
    handler_id = "shell-cache-qcount-#{System.unique_integer([:positive])}"
    counter = :counters.new(1, [])
    caller = self()

    :telemetry.attach(
      handler_id,
      [:ontic, :repo, :query],
      fn _event, _measurements, _metadata, {pid, ref} ->
        if self() == pid or pid in Process.get(:"$callers", []) do
          :counters.add(ref, 1, 1)
        end
      end,
      {caller, counter}
    )

    try do
      result = fun.()
      {result, :counters.get(counter, 1)}
    after
      :telemetry.detach(handler_id)
    end
  end

  test "bypasses ETS by default in :test to prevent cross-test pollution" do
    refute ShellCache.enabled?()
    calls = :counters.new(1, [])

    loader = fn ->
      :counters.add(calls, 1, 1)
      {:computed, :counters.get(calls, 1)}
    end

    assert ShellCache.fetch(:bypass_key, loader) == {:computed, 1}
    assert ShellCache.fetch(:bypass_key, loader) == {:computed, 2}
    assert :counters.get(calls, 1) == 2
  end

  test "caches hits, honors TTL, bypass, explicit invalidation, and async test scope isolation" do
    Ontic.TestEnv.put(:shell_cache_enabled, true)
    assert ShellCache.enabled?()

    table = :"shell_cache_test_#{System.unique_integer([:positive])}"
    name = :"shell_cache_srv_#{System.unique_integer([:positive])}"
    start_supervised!({ShellCache, name: name, table: table, topics: []})

    calls = :counters.new(1, [])

    loader = fn ->
      :counters.add(calls, 1, 1)
      {:val, :counters.get(calls, 1)}
    end

    # First call populates cache; second call within TTL hits ETS without running loader.
    assert ShellCache.fetch(:snap, loader, table: table, ttl_ms: 5_000, now_ms: 1_000) ==
             {:val, 1}

    assert ShellCache.fetch(:snap, loader, table: table, ttl_ms: 5_000, now_ms: 5_999) ==
             {:val, 1}

    assert :counters.get(calls, 1) == 1
    assert %{enabled?: true, entries: 1} = ShellCache.stats(table: table)

    # bypass: true recomputes directly.
    assert ShellCache.fetch(:snap, loader, table: table, bypass: true) == {:val, 2}

    # Expired TTL recomputes and refreshes ETS.
    assert ShellCache.fetch(:snap, loader, table: table, ttl_ms: 5_000, now_ms: 6_000) ==
             {:val, 3}

    assert ShellCache.fetch(:snap, loader, table: table, ttl_ms: 5_000, now_ms: 7_000) ==
             {:val, 3}

    # Explicit key invalidation removes only that key.
    assert ShellCache.fetch(:other, fn -> :kept end, table: table, now_ms: 7_000) == :kept
    assert :ok = ShellCache.invalidate_key(:snap, table: table)
    assert ShellCache.fetch(:snap, loader, table: table, now_ms: 7_001) == {:val, 4}
    assert ShellCache.fetch(:other, fn -> :reloaded end, table: table, now_ms: 7_001) == :kept

    # Full invalidation clears all entries in this scope and bumps generation.
    assert :ok = ShellCache.invalidate(table: table)

    assert ShellCache.fetch(:other, fn -> :fresh_other end, table: table, now_ms: 7_002) ==
             :fresh_other

    # Unlinked process outside this async owner never sees this test's cached entry.
    parent = self()

    spawn(fn ->
      val = ShellCache.fetch(:other, fn -> :isolated end, table: table, now_ms: 7_002)
      send(parent, {:outside, val})
    end)

    assert_receive {:outside, :isolated}
  end

  test "generation guard prevents an in-flight stale load from poisoning ETS after invalidation" do
    Ontic.TestEnv.put(:shell_cache_enabled, true)
    table = :"shell_cache_race_#{System.unique_integer([:positive])}"
    name = :"shell_cache_race_srv_#{System.unique_integer([:positive])}"
    start_supervised!({ShellCache, name: name, table: table, topics: []})

    result =
      ShellCache.fetch(
        :raced,
        fn ->
          # Invalidate while loader is running (simulates concurrent PubSub mutation).
          ShellCache.invalidate(table: table)
          :stale_value
        end,
        table: table,
        now_ms: 1_000
      )

    assert result == :stale_value
    assert ShellCache.stats(table: table).entries == 0

    assert ShellCache.fetch(:raced, fn -> :fresh_value end, table: table, now_ms: 1_001) ==
             :fresh_value
  end

  test "PubSub events invalidate on leading edge, coalesce bursts across 100ms, and ignore ephemeral activity" do
    Ontic.TestEnv.put(:shell_cache_enabled, true)
    topic = "shell_cache_test:#{System.unique_integer([:positive])}"
    table = :"shell_cache_pubsub_#{System.unique_integer([:positive])}"
    name = :"shell_cache_pubsub_srv_#{System.unique_integer([:positive])}"

    pid =
      start_supervised!(
        {ShellCache, name: name, table: table, topics: [topic], coalesce_ms: 60_000}
      )

    assert ShellCache.fetch(:k, fn -> :v1 end, table: table, now_ms: 100) == :v1
    assert ShellCache.fetch(:k, fn -> :v2 end, table: table, now_ms: 101) == :v1

    # Ephemeral heartbeats must NOT invalidate the cache.
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:workers, :activity, "bw-123"})
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:fleet_changed, "annex", :load})
    state = :sys.get_state(pid)
    assert state.invalidations == 0
    assert ShellCache.fetch(:k, fn -> :v2 end, table: table, now_ms: 102) == :v1

    # First real event invalidates immediately (leading edge) and arms one coalesce timer.
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:attention, :changed})
    state = :sys.get_state(pid)
    assert state.invalidations == 1
    assert state.coalesce_timer != nil
    assert state.coalesced_events == 0
    assert ShellCache.fetch(:k, fn -> :v2 end, table: table, now_ms: 103) == :v2

    # Additional events in the coalesce window increment coalesced_events without new timers.
    timer = state.coalesce_timer
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:thread_changed, {:chat, "a1"}})
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:mcpd_cards, %{cards: []}})
    state = :sys.get_state(pid)
    assert state.coalesce_timer == timer
    assert state.dirty? == true
    assert state.coalesced_events == 2

    # Trigger trailing flush directly (deterministic, no sleep) and confirm sweep + gen bump.
    send(pid, :flush_invalidation)
    state = :sys.get_state(pid)
    assert state.coalesce_timer == nil
    assert state.dirty? == false
    assert ShellCache.stats(table: table).entries == 0
    assert ShellCache.fetch(:k, fn -> :v3 end, table: table, now_ms: 104) == :v3
  end

  test "100ms trailing flush sweeps only stale generations and preserves fresh gen+1 entries" do
    Ontic.TestEnv.put(:shell_cache_enabled, true)
    topic = "shell_cache_fresh_#{System.unique_integer([:positive])}"
    table = :"shell_cache_fresh_#{System.unique_integer([:positive])}"
    name = :"shell_cache_fresh_srv_#{System.unique_integer([:positive])}"

    pid =
      start_supervised!(
        {ShellCache, name: name, table: table, topics: [topic], coalesce_ms: 60_000}
      )

    # Seed two keys at gen 0.
    assert ShellCache.fetch(:fresh_key, fn -> :old_fresh end, table: table, now_ms: 100) ==
             :old_fresh

    assert ShellCache.fetch(:stale_key, fn -> :old_stale end, table: table, now_ms: 100) ==
             :old_stale

    assert ShellCache.stats(table: table) == %{enabled?: true, generation: 0, entries: 2}

    # Single PubSub event bumps generation 0 -> 1 and schedules :flush_invalidation (dirty?: false).
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:attention, :changed})
    state = :sys.get_state(pid)
    assert state.dirty? == false
    assert state.coalesce_timer != nil
    assert ShellCache.stats(table: table).generation == 1

    # Fresh computation writes :fresh_key at gen 1 before the 100ms flush timer fires.
    calls = :counters.new(1, [])

    fresh_loader = fn ->
      :counters.add(calls, 1, 1)
      {:new_fresh, :counters.get(calls, 1)}
    end

    assert ShellCache.fetch(:fresh_key, fresh_loader, table: table, now_ms: 110) ==
             {:new_fresh, 1}

    # When :flush_invalidation fires with dirty? == false, stale gen-0 :stale_key is swept
    # while fresh gen-1 :fresh_key MUST survive intact without recomputing!
    send(pid, :flush_invalidation)
    state = :sys.get_state(pid)
    assert state.coalesce_timer == nil
    assert state.dirty? == false
    assert ShellCache.stats(table: table) == %{enabled?: true, generation: 1, entries: 1}

    assert ShellCache.fetch(:fresh_key, fresh_loader, table: table, now_ms: 120) ==
             {:new_fresh, 1}

    assert :counters.get(calls, 1) == 1
  end

  test "get_or_load/1 returns a complete shell snapshot and serves cache hits with zero SQL queries" do
    Ontic.TestEnv.put(:shell_cache_enabled, true)
    table = :"shell_cache_snap_#{System.unique_integer([:positive])}"
    name = :"shell_cache_snap_srv_#{System.unique_integer([:positive])}"
    start_supervised!({ShellCache, name: name, table: table, topics: []})

    {snap1, q1} = count_repo_queries(fn -> ShellCache.get_or_load(table: table) end)
    assert q1 > 0
    assert is_list(snap1.agents)
    assert is_list(snap1.presence)
    assert %Ontic.Attention{} = snap1.attention
    assert is_map(snap1.waiting_by)
    assert is_list(snap1.chords)
    assert is_map(snap1.thread_groups)
    assert is_list(snap1.project_children)
    assert {_, _} = snap1.toolbar_data
    assert snap1.entities == nil

    {snap2, q2} = count_repo_queries(fn -> ShellCache.get_or_load(table: table) end)
    assert q2 == 0
    assert snap2 == snap1
  end

  test "the threads come as last read, at once, until somebody reads them again" do
    Ontic.TestEnv.put(:shell_cache_enabled, true)
    table = :"shell_cache_threads_#{System.unique_integer([:positive])}"
    name = :"shell_cache_threads_srv_#{System.unique_integer([:positive])}"
    start_supervised!({ShellCache, name: name, table: table, topics: []})
    Ontic.ToolsHelpers.seed!()
    pm = Ontic.Agents.get("triage-pm")
    {:ok, _} = Ontic.Threads.create_standalone(%{agent: pm, title: "Day desk"}, by: :owner)

    names = fn {{threads, _tucked}, _fresh?} -> Enum.map(threads, & &1.name) end
    first = ShellCache.last_threads(table: table)
    assert "Day desk" in names.(first)
    assert {_, true} = first

    Ontic.Repo.update_all(Ontic.Threads.Thread, set: [title: "Night desk"])
    ShellCache.invalidate(table: table)
    send(name, :flush_invalidation)
    :sys.get_state(name)

    {{read, fresh?}, queries} =
      count_repo_queries(fn -> ShellCache.last_threads(table: table) end)

    assert {read, fresh?, queries} == {elem(first, 0), false, 0}
    ShellCache.read_threads(table: table)
    assert {_, true} = again = ShellCache.last_threads(table: table)
    assert "Night desk" in names.(again)
  end
end
