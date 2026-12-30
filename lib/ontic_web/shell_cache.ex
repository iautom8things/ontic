defmodule OnticWeb.ShellCache do
  @moduledoc """
  Process-shared ETS read cache for LiveView shell mount snapshots
  (`Agents.list`, `Presence.threads`, `Attention.state`, `DomainFocus.waiting_by`,
  `Nav.chords`, `Nav.project_children`, `Nav.toolbar_data`, `ThreadGroups.index`).

  Reads go straight to a `:public` ETS table with `read_concurrency: true` and
  never serialize through the GenServer. The GenServer subscribes to Ontic's
  PubSub topics and invalidates the cache on change using leading-edge
  generation bumps plus trailing-edge 100 ms burst coalescing, backed by a short
  safety TTL (5 s by default).

  The threads are the slow read, so they are kept apart: a page takes them as they were
  last read (`last_threads/1`), also when something changed since, and reads them again
  in a task once it stands.

  ## Test & Sandbox Safety

  To prevent cross-test pollution, the cache automatically bypasses ETS and
  computes fresh values whenever running in `:test` (unless explicitly opted in
  via `Ontic.TestEnv.put(:shell_cache_enabled, true)`), when
  `Ontic.Env.get(:shell_cache_enabled, true) == false`, or when `Ontic.Repo` is
  configured with `Ecto.Adapters.SQL.Sandbox`. When enabled in `:test`, entries
  are scoped per `Ontic.Env.async_owner()` so `async: true` tests stay isolated.
  """
  use GenServer

  alias Ontic.{Agents, Attention, Flows, PrWatcher, Repo, Schedules, ThreadGroups, Watches}
  alias Ontic.Agents.Presence
  alias Ontic.Fleet.{Peer, Remote}
  alias Ontic.Workers.{Commitment, Server}
  alias OnticWeb.{DomainFocus, Entities, Nav}

  @default_name __MODULE__
  @default_table :ontic_shell_cache
  @default_ttl_ms 5_000
  @default_coalesce_ms 100

  @type snapshot :: %{
          agents: [map()],
          presence: [Presence.thread()] | nil,
          attention: Attention.t(),
          waiting_by: %{(DomainFocus.focus() | :everywhere) => non_neg_integer()},
          chords: [map()],
          thread_groups: map(),
          tuck_counts: %{settled_count: non_neg_integer(), snoozed_count: non_neg_integer()},
          project_children: [Nav.child()],
          toolbar_data: {String.t() | nil, map() | nil},
          entities: map() | nil,
          fresh?: boolean()
        }

  @typedoc "Every thread with a row, and how many are settled or snoozed."
  @type threads_read :: {[Presence.thread()], map()}

  ## Lifecycle

  @doc "Starts the shell cache GenServer and owns its ETS table."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, @default_name)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "The default PubSub topics that invalidate cached shell snapshots."
  @spec topics() :: [String.t()]
  def topics do
    [
      Attention.topic(),
      Presence.topic(),
      Ontic.Env.test_topic("agents"),
      Ontic.Env.test_topic("profiles"),
      Ontic.Env.test_topic("projects"),
      Ontic.Env.test_topic("spaces"),
      Ontic.Env.test_topic("workers"),
      Server.topic(),
      Schedules.topic(),
      Watches.topic(),
      PrWatcher.topic(),
      Flows.topic(),
      Commitment.topic(),
      Peer.topic(),
      Ontic.Env.test_topic("bw"),
      DomainFocus.topic()
    ]
    |> Enum.uniq()
  end

  ## Public API

  if Mix.env() == :test do
    @doc """
    Whether ETS caching is active for the current caller.

    Defaults to `false` in `:test` so tests never see stale cross-test state;
    unit tests can opt in per process with `Ontic.TestEnv.put(:shell_cache_enabled, true)`.
    """
    @spec enabled?() :: boolean()
    def enabled? do
      Ontic.Env.get(:shell_cache_enabled, false) == true
    end
  else
    @doc """
    Whether ETS caching is active for the current caller.

    Automatically returns `false` when `Ontic.Env.get(:shell_cache_enabled, true)`
    is `false` or when `Ontic.Repo` uses `Ecto.Adapters.SQL.Sandbox`.
    """
    @spec enabled?() :: boolean()
    def enabled? do
      Ontic.Env.get(:shell_cache_enabled, true) == true and not sandbox_pool?()
    end

    defp sandbox_pool? do
      Repo.config()[:pool] == Ecto.Adapters.SQL.Sandbox
    rescue
      _ -> false
    end
  end

  @doc """
  Fetches `key` from ETS if fresh, otherwise computes `loader_fun.()`, stores it
  when no invalidation raced with the load, and returns the value.

  Options:
    * `:table` — ETS table name (default `#{inspect(@default_table)}`)
    * `:ttl_ms` — safety TTL in milliseconds (default `#{@default_ttl_ms}`)
    * `:now_ms` — monotonic timestamp override (for deterministic tests)
    * `:bypass` — when `true`, skips ETS even if caching is enabled
  """
  @spec fetch(term(), (-> value), keyword()) :: value when value: term()
  def fetch(key, loader_fun, opts \\ []) when is_function(loader_fun, 0) do
    table = Keyword.get(opts, :table, @default_table)

    if Keyword.get(opts, :bypass, false) or not enabled?() or :ets.whereis(table) == :undefined do
      loader_fun.()
    else
      ttl_ms = Keyword.get(opts, :ttl_ms, @default_ttl_ms)
      now_ms = Keyword.get_lazy(opts, :now_ms, fn -> System.monotonic_time(:millisecond) end)
      scope = scope_key()
      gen = current_gen(table, scope)
      entry_key = {:entry, scope, key}

      case :ets.lookup(table, entry_key) do
        [{^entry_key, value, stored_at, ^gen}] when now_ms - stored_at < ttl_ms ->
          value

        _miss_or_stale ->
          value = loader_fun.()

          # Guard against racing with a PubSub invalidation that fired mid-load.
          if current_gen(table, scope) == gen do
            :ets.insert(table, {entry_key, value, now_ms, gen})
          end

          value
      end
    end
  end

  @doc """
  The threads as they were last read, at once, and whether they are still fresh. Only the
  first caller after a start waits for a read. A caller that gets `false` shows them and
  then calls `read_threads/1` outside its own process.
  """
  @spec last_threads(keyword()) :: {threads_read(), boolean()}
  def last_threads(opts \\ []) do
    table = Keyword.get(opts, :table, @default_table)
    key = {:last_threads, scope_key()}

    with true <- enabled?() and :ets.whereis(table) != :undefined,
         [{^key, read, read_at, gen}] <- :ets.lookup(table, key) do
      age = System.monotonic_time(:millisecond) - read_at
      {read, gen == current_gen(table, scope_key()) and age < @default_ttl_ms}
    else
      _none -> {read_threads(opts), true}
    end
  end

  @doc "Reads the threads now and keeps them for `last_threads/1`."
  @spec read_threads(keyword()) :: threads_read()
  def read_threads(opts \\ []) do
    table = Keyword.get(opts, :table, @default_table)
    keep? = enabled?() and :ets.whereis(table) != :undefined
    key = {:last_threads, scope_key()}
    # From before the read, so a change during it leaves the threads out of date.
    now = System.monotonic_time(:millisecond)
    gen = if keep?, do: current_gen(table, scope_key())

    read = Repo.read_many([fn -> Presence.threads(Agents.list()) end, &Presence.tucked_counts/0])

    # A read that began later may have ended first.
    if keep? and not match?([{_, _, at, _}] when at > now, :ets.lookup(table, key)),
      do: :ets.insert(table, {key, read, now, gen})

    read
  end

  @doc """
  Loads (or returns from ETS) a complete shell mount snapshot for `hooks/shell.ex`.
  Its `presence` and `tuck_counts` come from `last_threads/1`, and `fresh?` says whether
  they are up to date.

  Options:
    * `:key` — explicit cache key override (default derived from shape options)
    * `:include_presence` — include the threads and the tucked counts (default `true`)
    * `:include_entities` — include `OnticWeb.Entities.load/0` (default `false`)
    * `:include_toolbar_domains` — load full `Nav.toolbar_data/0` vs `{Nav.workers_count(), nil}` (default `true`)
    * `:typed_attention` — pass `typed:` to `Attention.state/1` (default `false`)
    * `:table`, `:ttl_ms`, `:now_ms`, `:bypass` — forwarded to `fetch/3`
  """
  @spec get_or_load(keyword()) :: snapshot()
  def get_or_load(opts \\ []) when is_list(opts) do
    include_presence? = Keyword.get(opts, :include_presence, true)
    include_entities? = Keyword.get(opts, :include_entities, false)
    include_toolbar_domains? = Keyword.get(opts, :include_toolbar_domains, true)
    typed_attention? = Keyword.get(opts, :typed_attention, false)

    cache_key =
      Keyword.get(
        opts,
        :key,
        {:shell_snapshot, include_entities?, include_toolbar_domains?, typed_attention?}
      )

    snapshot =
      fetch(
        cache_key,
        fn -> load_snapshot(include_entities?, include_toolbar_domains?, typed_attention?) end,
        opts
      )

    {{presence, tuck_counts}, fresh?} =
      if include_presence?, do: last_threads(opts), else: {{nil, nil}, true}

    Map.merge(snapshot, %{presence: presence, tuck_counts: tuck_counts, fresh?: fresh?})
  end

  @doc """
  Immediately invalidates all cached entries for the current scope (or `:all`
  scopes when `scope: :all` is passed) and bumps the generation counter.
  """
  @spec invalidate(keyword()) :: :ok
  def invalidate(opts \\ []) do
    table = Keyword.get(opts, :table, @default_table)

    if :ets.whereis(table) != :undefined do
      case Keyword.get(opts, :scope, scope_key()) do
        :all ->
          bump_all_generations(table)
          :ets.match_delete(table, {{:entry, :_, :_}, :_, :_, :_})

        scope ->
          bump_gen(table, scope)
          :ets.match_delete(table, {{:entry, scope, :_}, :_, :_, :_})
      end
    end

    :ok
  end

  @doc "Immediately deletes a single cached `key` for the current scope."
  @spec invalidate_key(term(), keyword()) :: :ok
  def invalidate_key(key, opts \\ []) do
    table = Keyword.get(opts, :table, @default_table)

    if :ets.whereis(table) != :undefined do
      :ets.delete(table, {:entry, scope_key(), key})
    end

    :ok
  end

  @doc "Returns lightweight diagnostics for observability and tests."
  @spec stats(keyword()) :: %{
          enabled?: boolean(),
          generation: non_neg_integer(),
          entries: non_neg_integer()
        }
  def stats(opts \\ []) do
    table = Keyword.get(opts, :table, @default_table)
    scope = scope_key()

    if :ets.whereis(table) == :undefined do
      %{enabled?: enabled?(), generation: 0, entries: 0}
    else
      entries =
        table
        |> :ets.match({{:entry, scope, :"$1"}, :_, :_, :_})
        |> length()

      %{
        enabled?: enabled?(),
        generation: current_gen(table, scope),
        entries: entries
      }
    end
  end

  ## GenServer callbacks

  @impl GenServer
  def init(opts) do
    table = Keyword.get(opts, :table, @default_table)
    coalesce_ms = Keyword.get(opts, :coalesce_ms, @default_coalesce_ms)
    sub_topics = Keyword.get_lazy(opts, :topics, &topics/0)
    scope = Keyword.get(opts, :scope, :all)

    if :ets.whereis(table) == :undefined do
      :ets.new(table, [
        :named_table,
        :public,
        :set,
        read_concurrency: true,
        write_concurrency: true
      ])
    end

    if Process.whereis(Ontic.PubSub) do
      Enum.each(sub_topics, &Phoenix.PubSub.subscribe(Ontic.PubSub, &1))
    end

    {:ok,
     %{
       table: table,
       coalesce_ms: coalesce_ms,
       scope: scope,
       coalesce_timer: nil,
       dirty?: false,
       invalidations: 0,
       coalesced_events: 0
     }}
  end

  # A worker's activity beat does not change a DB shell snapshot, nor does the load of a
  # linked machine.
  @impl GenServer
  def handle_info({:workers, :activity, _ref}, state), do: {:noreply, state}
  def handle_info({:fleet_changed, _name, :load}, state), do: {:noreply, state}

  def handle_info(:flush_invalidation, state) do
    if state.dirty? do
      bump_scope(state.table, state.scope)
    end

    sweep_stale_entries(state.table, state.scope)

    {:noreply, %{state | coalesce_timer: nil, dirty?: false}}
  end

  # Any other subscribed PubSub notification invalidates on leading edge and
  # coalesces bursts across a 100 ms window before sweeping ETS entries.
  def handle_info(_pubsub_event, %{coalesce_timer: nil} = state) do
    bump_scope(state.table, state.scope)
    timer = Process.send_after(self(), :flush_invalidation, state.coalesce_ms)

    {:noreply,
     %{
       state
       | coalesce_timer: timer,
         dirty?: false,
         invalidations: state.invalidations + 1
     }}
  end

  def handle_info(_pubsub_event, state) do
    {:noreply, %{state | dirty?: true, coalesced_events: state.coalesced_events + 1}}
  end

  ## Snapshot loader

  defp load_snapshot(include_entities?, include_toolbar_domains?, typed_attention?) do
    agents = Agents.list()

    reads = [
      fn ->
        Attention.state(agents: false, agents_list: agents, typed: typed_attention?)
      end,
      &Nav.chords/0,
      &ThreadGroups.index/0,
      &Nav.project_children/0,
      fn ->
        if include_toolbar_domains?, do: Nav.toolbar_data(), else: {Nav.workers_count(), nil}
      end,
      fn -> if include_entities?, do: Entities.load(), else: nil end
    ]

    {attention, chords, thread_groups, project_children, toolbar_data, entities} =
      Repo.read_many(reads)

    waiting_by = compute_waiting_by(attention)

    %{
      agents: agents,
      attention: attention,
      waiting_by: waiting_by,
      chords: chords,
      thread_groups: thread_groups,
      project_children: project_children,
      toolbar_data: toolbar_data,
      entities: entities
    }
  end

  defp compute_waiting_by(%Attention{count: 0}), do: %{}

  defp compute_waiting_by(%Attention{rows: rows, count: count}) do
    {remote, local} = Enum.split_with(rows, &(&1.source == :peer))

    shown =
      try do
        DomainFocus.waiting_by(local)
      rescue
        _ -> nil
      end

    case shown do
      nil ->
        %{}

      shown ->
        DomainFocus.order()
        |> Map.new(fn focus ->
          hidden_local = length(local) - Map.get(shown, focus, length(local))
          hidden_remote = Enum.count(remote, &(not Remote.in_focus?(&1.data.domain, focus)))
          {focus, max(count - hidden_local - hidden_remote, 0)}
        end)
        |> Map.put(
          :everywhere,
          Map.get(shown, :everywhere, 0) +
            Enum.count(remote, &is_nil(&1.data.domain)) +
            max(count - length(local) - length(remote), 0)
        )
    end
  end

  ## ETS helpers

  defp scope_key, do: Ontic.Env.async_owner()

  defp current_gen(table, scope) do
    case :ets.lookup(table, {:gen, scope}) do
      [{_, gen}] -> gen
      [] -> 0
    end
  end

  defp bump_gen(table, scope) do
    :ets.update_counter(table, {:gen, scope}, {2, 1}, {{:gen, scope}, 0})
  end

  defp bump_all_generations(table) do
    scopes =
      ([nil] ++
         for([scope] <- :ets.match(table, {{:gen, :"$1"}, :_}), do: scope) ++
         for([scope] <- :ets.match(table, {{:entry, :"$1", :_}, :_, :_, :_}), do: scope))
      |> Enum.uniq()

    Enum.each(scopes, &bump_gen(table, &1))
    :ok
  end

  defp bump_scope(table, :all), do: bump_all_generations(table)
  defp bump_scope(table, scope), do: bump_gen(table, scope)

  defp sweep_stale_entries(table, :all) do
    gens =
      table
      |> :ets.match({{:gen, :"$1"}, :"$2"})
      |> Map.new(fn [scope, gen] -> {scope, gen} end)

    table
    |> :ets.match({{:entry, :"$1", :"$2"}, :_, :_, :"$3"})
    |> Enum.each(fn [entry_scope, key, stored_gen] ->
      if stored_gen < Map.get(gens, entry_scope, 0) do
        :ets.delete(table, {:entry, entry_scope, key})
      end
    end)

    :ok
  end

  defp sweep_stale_entries(table, scope) do
    gen = current_gen(table, scope)

    :ets.select_delete(table, [
      {{{:entry, scope, :_}, :_, :_, :"$1"}, [{:<, :"$1", gen}], [true]}
    ])

    :ok
  end
end
