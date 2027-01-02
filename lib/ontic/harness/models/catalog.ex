defmodule Ontic.Harness.Models.Catalog do
  @moduledoc """
  The models each harness profile really offers (ontic.helpers.models_catalog),
  as the harness itself last reported them: Claude's `initialize` reply,
  Codex's `model/list` and an ACP agent's `session/new` config options.

  A session writes what its handshake reported (`put/3`, keyed by the
  session's harness and profile), and the model-free refresher
  (`Ontic.Harness.Models.Refresh`) fills every installed profile at boot,
  every 24 hours, on `refresh/2` and, through `refresh/1`, when
  `Ontic.Canary` finds the harness's executable replaced, so a profile the
  owner has not run yet still lists its models. Readers go through
  `Ontic.Harness.Models`, which falls back to the static list until a
  profile has been captured.

  One process owns a protected ETS table of `{key, entries, captured_at}`
  rows that every reader reads directly. Under test, an async test's rows
  carry its owner in the key (`put_for_test/3`, `reset_owner!/1`), as
  `Ontic.Repos.Catalog` does, so tests never see each other's catalog.
  """
  use GenServer

  require Logger

  alias Ontic.Harness.Models
  alias Ontic.Harness.Models.Refresh

  @table :ontic_models_catalog
  @day to_timeout(hour: 24)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The captured entries for `harness` on `profile`, or [] when none were."
  @spec entries(Models.harness(), String.t()) :: [Models.entry()]
  def entries(harness, profile) do
    case :ets.lookup(@table, key(harness, profile)) do
      [{_, entries, _at}] -> entries
      [] -> []
    end
  rescue
    ArgumentError -> []
  end

  @doc "When `harness` on `profile` was last captured, or nil."
  @spec captured_at(Models.harness(), String.t()) :: DateTime.t() | nil
  def captured_at(harness, profile) do
    case :ets.lookup(@table, key(harness, profile)) do
      [{_, _entries, at}] -> at
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc """
  Stores what `harness` reported on `profile`. An empty list keeps what the
  catalog had, so a reply with no models never empties a picker.

  With `keep_defaults: true` (an ACP resume or load, which reports the level
  the session last ran at rather than the default), an entry with no default
  effort keeps the one the catalog already had for that model.
  """
  @spec put(Models.harness(), String.t(), [Models.entry()], keyword()) :: :ok
  def put(harness, profile, entries, opts \\ [])

  def put(_harness, _profile, [], _opts), do: :ok

  def put(harness, profile, entries, opts) when is_binary(profile) do
    GenServer.call(
      __MODULE__,
      {:put, key(harness, profile), defaults(harness, profile, entries),
       Keyword.get(opts, :keep_defaults, false)}
    )
  end

  def put(_harness, _profile, _entries, _opts), do: :ok

  @doc """
  Fills the default effort a harness's own answer leaves out. Claude's
  `initialize` names none, so each Claude model that takes the profile's
  `effortLevel` (`Ontic.Harness.Claude.profile_effort/1`) gets it as its
  default; an entry that already has one keeps it.
  """
  @spec defaults(Models.harness(), String.t(), [Models.entry()]) :: [Models.entry()]
  def defaults(:claude, profile, entries) do
    case Ontic.Harness.Claude.profile_effort(profile) do
      nil -> entries
      level -> Enum.map(entries, &default_to(&1, level))
    end
  end

  def defaults(_harness, _profile, entries), do: entries

  defp default_to(%{default_effort: nil, efforts: levels} = entry, level) do
    if level in levels, do: %{entry | default_effort: level}, else: entry
  end

  defp default_to(entry, _level), do: entry

  @doc """
  Asks the refresher to read every installed profile of `harness` again, in
  the background. Answers at once.
  """
  @spec refresh(Models.harness()) :: :ok
  def refresh(harness), do: GenServer.cast(__MODULE__, {:refresh, harness})

  @doc """
  Asks the refresher to read `harness` on `profile` again, in the
  background. Answers at once.
  """
  @spec refresh(Models.harness(), String.t()) :: :ok
  def refresh(harness, profile), do: GenServer.cast(__MODULE__, {:refresh, [{harness, profile}]})

  @doc "ACP sessions populate their own models on session/new."
  def refresh_native(profiles) do
    for h <- [:claude, :codex], "default" in Map.get(profiles, h, []), do: refresh(h, "default")
    :ok
  end

  @doc false
  def put_for_test(harness, profile, entries),
    do:
      GenServer.call(
        __MODULE__,
        {:put, key(harness, profile), Enum.map(entries, &entry/1), false}
      )

  @doc false
  def reset_owner!(owner) when is_pid(owner),
    do: GenServer.call(__MODULE__, {:reset_owner, owner})

  @doc false
  def reset!, do: GenServer.call(__MODULE__, :reset)

  @doc """
  A normalized entry from the fields a harness reported. Efforts outside
  `Ontic.Harness.Models.levels/0` are dropped, and a default effort that
  was dropped goes nil.
  """
  @spec entry(map()) :: Models.entry()
  def entry(fields) do
    efforts = Enum.filter(Map.get(fields, :efforts) || [], &(&1 in Models.levels()))
    default = Map.get(fields, :default_effort)
    tiers = Map.get(fields, :tiers) || []

    %{
      id: fields.id,
      label: Map.get(fields, :label) || Models.label(fields.id),
      efforts: efforts,
      default_effort: if(default in efforts, do: default),
      fast?: Map.get(fields, :fast?, tiers != []) == true,
      tiers: tiers,
      default_tier: Map.get(fields, :default_tier),
      daybreak: Map.get(fields, :daybreak),
      older?: Map.get(fields, :older?, false) == true,
      hidden?: Map.get(fields, :hidden?, false) == true
    }
  end

  if Mix.env() == :test do
    defp key(harness, profile) do
      case Ontic.Env.async_owner() do
        nil -> {harness, profile}
        owner -> {owner, harness, profile}
      end
    end
  else
    defp key(harness, profile), do: {harness, profile}
  end

  ## Server

  @impl GenServer
  def init(opts) do
    :ets.new(@table, [:named_table, :protected, :set, read_concurrency: true])
    refresh? = Keyword.get(opts, :refresh, true)
    if refresh?, do: send(self(), :tick)
    {:ok, %{task: nil, queue: [], refresh?: refresh?}}
  end

  @impl GenServer
  def handle_call({:put, key, entries, keep_defaults?}, _from, state) do
    entries = if keep_defaults?, do: keep_defaults(key, entries), else: entries
    :ets.insert(@table, {key, entries, DateTime.utc_now()})
    {:reply, :ok, state}
  end

  def handle_call({:reset_owner, owner}, _from, state) do
    :ets.match_delete(@table, {{owner, :_, :_}, :_, :_})
    {:reply, :ok, state}
  end

  def handle_call(:reset, _from, state) do
    :ets.delete_all_objects(@table)
    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_cast({:refresh, _what}, %{refresh?: false} = state), do: {:noreply, state}

  def handle_cast({:refresh, harness}, state) when is_atom(harness) do
    pairs = for {^harness, _profile} = pair <- Refresh.pairs(), do: pair
    {:noreply, run(enqueue(state, pairs))}
  end

  def handle_cast({:refresh, pairs}, state), do: {:noreply, run(enqueue(state, pairs))}

  @impl GenServer
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, @day)
    {:noreply, run(enqueue(state, Refresh.pairs()))}
  end

  def handle_info({ref, results}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])

    for {{harness, profile}, entries} <- results do
      :ets.insert(@table, {{harness, profile}, entries, DateTime.utc_now()})
    end

    {:noreply, run(%{state | task: nil})}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{task: %Task{ref: ref}} = state) do
    Logger.warning("models refresh: the task ended early")
    {:noreply, run(%{state | task: nil})}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp keep_defaults(key, entries) do
    known =
      case :ets.lookup(@table, key) do
        [{_, previous, _at}] -> Map.new(previous, &{&1.id, &1.default_effort})
        [] -> %{}
      end

    Enum.map(entries, fn entry -> default_to(entry, Map.get(known, entry.id)) end)
  end

  defp enqueue(state, pairs), do: %{state | queue: Enum.uniq(state.queue ++ pairs)}

  # One task at a time, the rest queued. The supervisor has no max_children:
  # it can count a task that has already answered, and refusing the next one
  # would crash this process and lose the table.
  defp run(%{task: nil, queue: [_ | _] = pairs} = state) do
    task =
      Task.Supervisor.async_nolink(Ontic.Harness.Models.Tasks, fn ->
        for pair <- pairs, entries = read(pair), do: {pair, entries}
      end)

    %{state | task: task, queue: []}
  end

  defp run(state), do: state

  # A probe that fails keeps what the catalog had, and says so in the log.
  defp read({harness, profile} = pair) do
    case Refresh.probe(pair) do
      {:ok, [_ | _] = entries} ->
        defaults(harness, profile, entries)

      {:ok, []} ->
        Logger.warning("models refresh: #{harness} #{profile} listed no models")
        nil

      {:error, failure} ->
        Logger.warning("models refresh: #{harness} #{profile}: #{Refresh.failure_text(failure)}")
        nil
    end
  end
end
