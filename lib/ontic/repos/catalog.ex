defmodule Ontic.Repos.Catalog do
  @moduledoc "An ETS snapshot of local repos, refreshed on demand in the background."

  use GenServer

  alias Ontic.Bw.Boards
  alias Ontic.Ops.Disk
  alias Ontic.{Paths, Repos}
  alias Ontic.Repos.{Domain, GitMeta}

  @table :ontic_repos_catalog
  @topic "repos:catalog"
  @root_limit 500
  @disk_opts [timeout: 1_000]
  @primary_opts [primary_only: true] ++ @disk_opts
  @empty %{entries: %{}, paths: %{}, last_scan_at: nil, root_errors: %{}, error: nil}

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Returns entries sorted by name. Pass :domain to select one domain."
  def list(opts \\ []) do
    domain = Keyword.get(opts, :domain)

    snapshot_entries()
    |> Map.values()
    |> Enum.filter(&(domain == nil or &1.domain == domain))
    |> Enum.sort_by(&{String.downcase(&1.display_name), &1.repo_key})
  end

  @doc """
  Waits up to `timeout` ms for the first scan when none has finished yet
  (`last_scan_at` nil, as on a cold boot), so a lookup right after a
  restart finds the repos on disk. Answers `:ok` once a scan has finished,
  or `{:error, :timeout}`.
  """
  @spec ensure_loaded(timeout()) :: :ok | {:error, :timeout}
  def ensure_loaded(timeout \\ 5_000) do
    if status().last_scan_at do
      :ok
    else
      Phoenix.PubSub.subscribe(Ontic.PubSub, @topic)
      refresh()

      result =
        receive do
          {:repos_catalog_updated, _count} -> :ok
        after
          timeout -> {:error, :timeout}
        end

      Phoenix.PubSub.unsubscribe(Ontic.PubSub, @topic)
      result
    end
  end

  def by_key(key), do: lookup({:const, key})

  def by_path(path) do
    lookup({:map_get, {:const, Path.expand(path)}, :"$2"})
  end

  if Mix.env() == :test do
    def refresh do
      if Ontic.Env.async_owner(), do: :ok, else: GenServer.cast(__MODULE__, :refresh)
    end

    def ensure_fresh(max_age_ms) when is_integer(max_age_ms) and max_age_ms >= 0 do
      if Ontic.Env.async_owner(),
        do: :ok,
        else: GenServer.cast(__MODULE__, {:ensure_fresh, max_age_ms})
    end

    def status do
      case :ets.lookup(@table, snapshot_key()) do
        [{_, _entries, _paths, status}] ->
          status

        [] ->
          @empty
          |> Map.take([:last_scan_at, :root_errors, :error])
          |> Map.merge(%{refreshing?: false, count: 0})
      end
    end

    @doc false
    def put_for_test(entry),
      do: GenServer.call(__MODULE__, {:put_for_test, snapshot_key(), entry})

    @doc false
    def reset! do
      case Ontic.Env.async_owner() do
        nil -> GenServer.call(__MODULE__, :reset)
        owner -> reset_owner!(owner)
      end
    end

    @doc false
    def reset_owner!(owner) when is_pid(owner),
      do: GenServer.call(__MODULE__, {:reset_owner, owner})

    defp snapshot_key do
      case Ontic.Env.async_owner() do
        nil -> :snapshot
        owner -> {:snapshot, owner}
      end
    end

    defp snapshot_entries do
      case :ets.lookup(@table, snapshot_key()) do
        [{_, entries, _paths, _status}] -> entries
        [] -> %{}
      end
    end
  else
    def refresh, do: GenServer.cast(__MODULE__, :refresh)

    def ensure_fresh(max_age_ms) when is_integer(max_age_ms) and max_age_ms >= 0,
      do: GenServer.cast(__MODULE__, {:ensure_fresh, max_age_ms})

    def status, do: :ets.lookup_element(@table, :snapshot, 4)

    @doc false
    def put_for_test(entry), do: GenServer.call(__MODULE__, {:put_for_test, :snapshot, entry})

    @doc false
    def reset!, do: GenServer.call(__MODULE__, :reset)

    defp snapshot_key, do: :snapshot
    defp snapshot_entries, do: :ets.lookup_element(@table, :snapshot, 2)
  end

  @impl GenServer
  def init(nil) do
    :ets.new(@table, [:named_table, :protected, :set, read_concurrency: true])
    {:ok, reset()}
  end

  @impl GenServer
  def handle_cast(:refresh, %{task: nil} = state), do: {:noreply, start_scan(state)}
  def handle_cast(:refresh, state), do: {:noreply, %{state | dirty?: true}}

  def handle_cast({:ensure_fresh, max_age_ms}, %{task: nil} = state) do
    if is_nil(state.refreshed_at) or now() - state.refreshed_at >= max_age_ms,
      do: {:noreply, start_scan(state)},
      else: {:noreply, state}
  end

  def handle_cast({:ensure_fresh, _max_age_ms}, state), do: {:noreply, state}

  @impl GenServer
  def handle_call({:put_for_test, key, entry}, _from, state) do
    shot = snapshot(key)
    entries = Map.put(shot.entries, entry.repo_key, entry)
    publish(key, %{shot | entries: entries, paths: paths(entries)})
    {:reply, :ok, state}
  end

  def handle_call({:reset_owner, owner}, _from, state) do
    :ets.delete(@table, {:snapshot, owner})
    {:reply, :ok, state}
  end

  def handle_call(:reset, _from, state) do
    if state.task, do: Task.shutdown(state.task, :brutal_kill)
    {:reply, :ok, reset()}
  end

  @impl GenServer
  def handle_info({ref, {roots, entries, errors}}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])

    publish(%{
      entries: entries,
      paths: paths(entries),
      last_scan_at: DateTime.utc_now(),
      root_errors: errors,
      error: nil,
      refreshing?: false
    })

    Phoenix.PubSub.broadcast(Ontic.PubSub, @topic, {:repos_catalog_updated, map_size(entries)})
    {:noreply, finish(%{state | roots: roots, refreshed_at: now()})}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{task: %Task{ref: ref}} = state) do
    publish(%{snapshot() | refreshing?: false, error: :scan_failed})
    Phoenix.PubSub.broadcast(Ontic.PubSub, @topic, {:repos_catalog_updated, status().count})
    {:noreply, finish(state)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp reset do
    publish(Map.put(@empty, :refreshing?, false))
    %{task: nil, roots: %{}, refreshed_at: nil, dirty?: false}
  end

  defp start_scan(state) do
    publish(%{snapshot() | refreshing?: true, error: nil})
    task = Task.Supervisor.async_nolink(Ontic.Repos.Tasks, fn -> scan(state.roots) end)
    %{state | task: task, dirty?: false}
  end

  defp finish(%{dirty?: true} = state), do: start_scan(state)
  defp finish(state), do: %{state | task: nil}

  # Select inside ETS so a lookup copies only the matching entry. Both
  # indexes live in the same row, so a refresh replaces them together.
  defp lookup(key) do
    skey = snapshot_key()
    match = {{skey, :"$1", :"$2", :_}, [{:is_map_key, key, :"$1"}], [{:map_get, key, :"$1"}]}
    @table |> :ets.select([match]) |> List.first()
  end

  defp snapshot(key \\ :snapshot) do
    case :ets.lookup(@table, key) do
      [{^key, entries, paths, status}] ->
        Map.merge(status, %{entries: entries, paths: paths})

      [] ->
        Map.put(@empty, :refreshing?, false)
    end
  end

  defp publish(key \\ :snapshot, shot) do
    status =
      shot
      |> Map.take([:last_scan_at, :root_errors, :error, :refreshing?])
      |> Map.put(:count, map_size(shot.entries))

    :ets.insert(@table, {key, shot.entries, shot.paths, status})
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp scan(previous_roots) do
    boards = Boards.entries()
    listed = MapSet.new(boards, & &1.path)
    blocked = blocked_roots()

    {roots, errors} =
      Repos.config()
      |> Keyword.get(:roots, [])
      |> Enum.map(&Path.expand/1)
      |> Enum.uniq()
      |> Enum.reduce({%{}, %{}}, fn root, {roots, errors} ->
        case scan_root(root, blocked) do
          {:ok, repos, []} ->
            {Map.put(roots, root, repos), errors}

          {:ok, repos, _rejected} ->
            {Map.put(roots, root, repos), Map.put(errors, root, :malformed_packed_refs)}

          {:error, {:stalled, _} = reason, scanned, rejected} ->
            cached =
              previous_roots |> Map.get(root, %{}) |> Map.drop(rejected) |> Map.merge(scanned)

            {Map.put(roots, root, cached), Map.put(errors, root, reason)}

          {:error, reason, _scanned, _rejected} ->
            {roots, Map.put(errors, root, reason)}
        end
      end)

    entries =
      roots
      |> Map.values()
      |> Enum.flat_map(&Map.values/1)
      |> Enum.uniq_by(& &1.path)
      |> Enum.map(fn meta ->
        {domain, source} = Domain.classify(meta.path, meta.remote_owner, boards)

        Map.merge(meta, %{
          domain: domain,
          domain_source: source,
          bw_listed?: MapSet.member?(listed, meta.path)
        })
      end)
      |> Enum.group_by(& &1.repo_key)
      |> Enum.map(fn {key, checkouts} -> {key, primary(checkouts)} end)
      |> display_names()

    {roots, entries, errors}
  end

  @doc "Read one explicitly selected starter checkout without scanning its neighbors."
  def selected(folder) when is_binary(folder) do
    with true <- Ontic.Instances.starter?(),
         folder = Paths.expand_home(folder, Paths.home()),
         :absolute <- Path.type(folder),
         path = Path.expand(folder),
         blocked = blocked_roots(),
         false <- Enum.any?(blocked, &Domain.inside?(path, &1)),
         :ok <- directory_path(path),
         {:ok, meta} <- GitMeta.read(path, @primary_opts) do
      boards = Boards.entries()
      {domain, source} = Domain.classify(path, meta.remote_owner, boards)

      Map.merge(meta, %{
        selected?: true,
        display_name: meta.basename,
        domain: domain,
        domain_source: source,
        alternate_paths: [],
        bw_listed?: Enum.any?(boards, &(&1.path == path))
      })
    else
      _ -> nil
    end
  end

  @doc "The folders that Ontic never looks into for repos."
  @spec blocked_roots() :: [Path.t()]
  def blocked_roots do
    [
      Path.join(Paths.home(), "Documents"),
      Paths.vault_dir(),
      Paths.downloads_dir(),
      Paths.config_dir(),
      Paths.logs_dir(),
      "/tmp",
      "/var",
      "/private/tmp",
      "/private/var"
    ]
  end

  defp scan_root(root, blocked) do
    with false <- Enum.any?(blocked, &Domain.inside?(root, &1)),
         :ok <- directory_path(root),
         {:ok, names} <- Disk.ls(root, @disk_opts) do
      names
      |> Enum.sort()
      |> Enum.take(@root_limit)
      |> Enum.reduce_while({:ok, %{}, []}, fn name, {:ok, entries, rejected} ->
        path = Path.join(root, name)

        case scan_path(path, blocked) do
          {:ok, meta} -> {:cont, {:ok, Map.put(entries, path, meta), rejected}}
          {:error, {:stalled, _} = reason} -> {:halt, {:error, reason, entries, rejected}}
          {:error, :malformed_packed_refs} -> {:cont, {:ok, entries, [path | rejected]}}
          _ -> {:cont, {:ok, entries, rejected}}
        end
      end)
    else
      true -> {:error, :blocked, %{}, []}
      {:error, reason} -> {:error, reason, %{}, []}
    end
  end

  @doc "Whether `path` is a folder with no link on the way. It lists none of their targets."
  @spec directory_path(Path.t()) :: :ok | {:error, Disk.error()}
  def directory_path(path) do
    path
    |> Path.split()
    |> Enum.scan(&Path.join(&2, &1))
    |> Enum.reduce_while(:ok, fn part, :ok ->
      case directory(part) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp directory(path) do
    case Disk.lstat(path, @disk_opts) do
      {:ok, %{type: :directory}} -> :ok
      {:ok, _other} -> {:error, :enotdir}
      {:error, _} = error -> error
    end
  end

  defp scan_path(path, blocked) do
    with false <- Enum.any?(blocked, &Domain.inside?(path, &1)),
         :ok <- directory(path) do
      GitMeta.read(path, @primary_opts)
    end
  end

  defp primary(checkouts) do
    [primary | rest] =
      Enum.sort_by(
        checkouts,
        &{not &1.bw_listed?, -DateTime.to_unix(&1.last_activity_at), &1.path}
      )

    primary =
      if Enum.any?(rest, &(&1.domain != primary.domain)) do
        %{primary | domain: :personal, domain_source: :domain_conflict}
      else
        primary
      end

    Map.put(primary, :alternate_paths, Enum.map(rest, & &1.path))
  end

  defp display_names(entries) do
    counts = Enum.frequencies_by(entries, fn {_key, entry} -> String.downcase(entry.basename) end)

    Map.new(entries, fn {key, entry} ->
      name = if counts[String.downcase(entry.basename)] == 1, do: entry.basename, else: key
      {key, Map.put(entry, :display_name, name)}
    end)
  end

  defp paths(entries) do
    Map.new(
      for {key, entry} <- entries,
          path <- [entry.path | Map.get(entry, :alternate_paths, [])],
          do: {path, key}
    )
  end
end
