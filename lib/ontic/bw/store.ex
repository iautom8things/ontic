defmodule Ontic.Bw.Store do
  @moduledoc """
  Owns the board index. Readers use ETS while supervised tasks export tickets.
  An active export and its closed export must agree on the beadwork ref.
  """

  use GenServer

  alias Ontic.Bw
  alias Ontic.Bw.{Boards, BoardTasks, Normalize}

  @boards :ontic_bw_boards
  @tickets :ontic_bw_tickets
  @urls :ontic_bw_urls
  @active ~w(open in_progress deferred)
  @topic "bw:tickets"
  @retry_delays Enum.map([15, 30, 60, 120, 300], &to_timeout(second: &1))

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  if Mix.env() == :test do
    defp test_owner, do: Ontic.Env.async_owner()
    defp board_key(path), do: board_key(test_owner(), path)
    defp board_key(nil, path), do: path
    defp board_key(owner, path), do: {owner, path}

    @doc "Cached boards in registration order, including each board's load status."
    def boards do
      case test_owner() do
        nil ->
          @boards
          |> :ets.tab2list()
          |> Enum.filter(fn {key, _} -> is_binary(key) end)
          |> Enum.map(&elem(&1, 1))
          |> Enum.sort_by(& &1.position)

        owner ->
          @boards
          |> :ets.match_object({{owner, :_}, :_})
          |> Enum.map(&elem(&1, 1))
          |> Enum.sort_by(& &1.position)
      end
    end
  else
    defp test_owner, do: nil
    defp board_key(path), do: path

    @doc "Cached boards in registration order, including each board's load status."
    def boards do
      @boards
      |> :ets.tab2list()
      |> Enum.map(&elem(&1, 1))
      |> Enum.sort_by(& &1.position)
    end
  end

  @doc "The cached board metadata for a path."
  def board(path) do
    key = board_key(path)

    case :ets.lookup(@boards, key) do
      [{^key, entry}] -> entry
      [] -> nil
    end
  end

  @doc """
  What the ids of the cached tickets begin with, such as "app" for app-3k2. It steps from one
  prefix of a board to the next, so it reads a few rows of each board and no ticket.
  """
  @spec prefixes() :: [String.t()]
  def prefixes do
    boards() |> Enum.flat_map(&prefixes(board_key(&1.path), "")) |> Enum.uniq()
  end

  defp prefixes(board, after_id) do
    with {^board, id} <- :ets.next(@tickets, {board, after_id}),
         [prefix, _rest] <- String.split(id, "-", parts: 2) do
      # "." is the sign after "-", so this is past every id of the prefix.
      [prefix | prefixes(board, prefix <> ".")]
    else
      _end_or_other_board -> []
    end
  end

  @doc "The cached tickets on a board, including compact closed tickets."
  def list_tickets(path), do: Enum.map(rows(path), fn {_, ticket, _} -> public_ticket(ticket) end)

  @doc "A ticket without its description and comments, or nil."
  def get_summary(path, id) do
    case get_detail(path, id) do
      nil -> nil
      ticket -> Map.drop(ticket, ["description", "comments"])
    end
  end

  @doc "A cached ticket, or nil. For closed tickets, load the full body with Bw.show/4."
  def get_detail(path, id) do
    if ticket = raw_ticket(path, id), do: public_ticket(ticket)
  end

  @doc "Looks up an active ticket in a current snapshot, distinguishing absence from a fallback."
  def lookup_active(path, id) do
    with %{state: :ready, syncing?: false, dirty?: false, sha: sha, pending_deletes: pending} =
           entry <- board(path),
         false <- Map.has_key?(pending, id),
         ticket = get_detail(path, id),
         {:ok, ^sha} <- Boards.head_sha(path),
         ^entry <- board(path) do
      case ticket do
        %{"status" => status, "body_loaded?" => true} when status in @active -> {:ok, ticket}
        nil -> :missing
        _other -> :uncached
      end
    else
      _ -> :uncached
    end
  end

  @doc "Reuses a ticket URL until the board ref advances or a sync runs."
  def ticket_url(path, id, impl) do
    case test_owner() do
      nil ->
        key = {path, id, impl}

        case :ets.lookup(@urls, key) do
          [{^key, result}] ->
            result

          [] ->
            epoch = GenServer.call(__MODULE__, {:url_epoch, path})
            result = impl.url(path, id)
            if epoch, do: GenServer.call(__MODULE__, {:cache_url, key, epoch, result})
            result
        end

      owner ->
        key = {owner, path, id, impl}

        case :ets.lookup(@urls, key) do
          [{^key, result}] ->
            result

          [] ->
            result = impl.url(path, id)
            GenServer.call(__MODULE__, {:cache_test_url, key, result})
            result
        end
    end
  end

  defp raw_ticket(path, id) do
    case :ets.lookup(@tickets, {board_key(path), id}) do
      [{_, ticket, _marker}] -> ticket
      [] -> nil
    end
  end

  defp public_ticket(ticket), do: Map.drop(ticket, ["reported_blocks", "blocker_ids"])

  @doc "Finds an ID across boards in registration order, or on the named board."
  def find_by_id(id, opts) do
    opts
    |> selected_boards()
    |> Enum.find_value(fn %{path: path} ->
      if ticket = get_summary(path, id), do: {path, ticket}
    end)
  end

  @doc "Searches IDs, titles and snippets. Results are {path, summary} pairs."
  def search(query, opts) do
    query = query |> String.trim() |> String.downcase()

    if query == "" do
      []
    else
      for %{path: path, position: position} <- selected_boards(opts),
          ticket <- list_tickets(path),
          rank = rank(ticket, query),
          rank != nil do
        {{rank, position, ticket["id"]}, {path, Map.drop(ticket, ["description", "comments"])}}
      end
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.take(opts[:limit] || 12)
      |> Enum.map(&elem(&1, 1))
    end
  end

  defp selected_boards(opts) do
    for entry <- boards(),
        is_nil(opts[:board]) or opts[:board] in [entry.path, entry.slug],
        do: entry
  end

  defp rank(ticket, query) do
    id = String.downcase(ticket["id"])
    title = String.downcase(ticket["title"] || "")

    cond do
      id == query -> 0
      String.starts_with?(id, query) -> 1
      title == query -> 2
      String.starts_with?(title, query) -> 3
      String.contains?(title, query) -> 4
      String.contains?(ticket["search_text"], query) -> 5
      true -> nil
    end
  end

  @doc "Starts a SHA check for each board. Only a watcher tick can confirm an external deletion."
  def poll, do: GenServer.cast(__MODULE__, {:check, :tick})

  @doc "Starts both stages after boot or retries failed boards from the Tickets page."
  def warm, do: GenServer.cast(__MODULE__, {:check, :retry_failed})

  @doc """
  Checks active tickets and retries failed active reads immediately.
  Waits for the closed export when an active ticket disappears.
  """
  def refresh_active do
    if test_owner() do
      :ok
    else
      configured = config()
      entries = if GenServer.call(__MODULE__, :configured) != configured, do: Boards.entries()

      # Closed export can take seconds. Keep using its active snapshot while
      # that ref is current, and restart it if a caller sees a newer ref.
      stale =
        for entry <- boards(),
            entry.state == :active_ready and not entry.syncing?,
            Boards.head_sha(entry.path) != {:ok, entry.sha},
            do: {entry.path, entry.sha}

      GenServer.call(__MODULE__, {:refresh_active, configured, entries, stale}, :infinity)
    end
  end

  @doc "Pauses export commits until an Ontic sync finishes."
  def set_syncing(path, syncing?), do: GenServer.call(__MODULE__, {:syncing, path, syncing?})

  @doc "Updates a board after a serialized local write."
  def apply_write(path, old_sha, new_sha, tickets, deleted_ids) do
    GenServer.call(__MODULE__, {:write, path, old_sha, new_sha, tickets, deleted_ids})
  end

  @doc false
  def cached_marker(path, id, updated_at) do
    case :ets.lookup(@tickets, {board_key(path), id}) do
      [{_, _, {^updated_at, marker}}] -> marker
      _ -> nil
    end
  end

  @doc false
  def cache_marker(path, id, updated_at, marker) do
    GenServer.call(__MODULE__, {:marker, {board_key(path), id}, updated_at, marker})
  end

  @doc false
  def reset! do
    case test_owner() do
      nil -> GenServer.call(__MODULE__, :reset)
      owner -> reset_owner!(owner)
    end
  end

  @doc false
  def reset_owner!(owner) when is_pid(owner),
    do: GenServer.call(__MODULE__, {:reset_owner, owner})

  @doc false
  def put_for_test(board, tickets),
    do: GenServer.call(__MODULE__, {:seed, test_owner(), board, tickets})

  @impl GenServer
  def init(nil) do
    :ets.new(@boards, [:named_table, :protected, read_concurrency: true])
    :ets.new(@tickets, [:named_table, :protected, :ordered_set, read_concurrency: true])
    :ets.new(@urls, [:named_table, :protected, :ordered_set, read_concurrency: true])

    Phoenix.PubSub.subscribe(Ontic.PubSub, "bw")
    {:ok, empty()}
  end

  defp empty do
    %{jobs: %{}, checks: %{}, tick: 0, callers: [], configured: nil, syncing: MapSet.new()}
  end

  @impl GenServer
  def handle_call(:configured, _from, state), do: {:reply, state.configured, state}

  def handle_call({:refresh_active, configured, entries, stale}, from, state) do
    state =
      if is_list(entries) and configured != state.configured and configured == config(),
        do: install_registry(state, configured, entries),
        else: state

    state = state |> restart_closed(stale) |> check_all(:refresh)
    {:noreply, reply_to_active(%{state | callers: [from | state.callers]})}
  end

  def handle_call({:syncing, path, syncing?}, _from, state) do
    clear_urls(path)

    syncing =
      if syncing?, do: MapSet.put(state.syncing, path), else: MapSet.delete(state.syncing, path)

    state = %{state | syncing: syncing}

    state =
      case board(path) do
        nil ->
          state

        entry ->
          put_board(%{entry | syncing?: syncing?})
          if syncing?, do: dirty(state, path), else: reload(state, path)
      end

    {:reply, :ok, reply_to_active(state)}
  end

  def handle_call({:write, path, old_sha, new_sha, tickets, deletes}, _from, state) do
    case board(path) do
      nil ->
        {:reply, :ok, state}

      entry ->
        state = apply_delta(state, entry, old_sha, new_sha, tickets, deletes)
        {:reply, :ok, state}
    end
  end

  # A reset with no async owner clears the shared index only. Rows an
  # async test seeded under its own pid stay until that test's
  # reset_owner, so an on_exit reset (which runs with no owner) never wipes
  # a test still running beside it.
  def handle_call(:reset, _from, state) do
    Enum.each(state.jobs, fn {_path, job} -> stop(job) end)
    Enum.each(state.callers, &GenServer.reply(&1, :ok))
    :ets.select_delete(@boards, [{{:"$1", :_}, [{:is_binary, :"$1"}], [true]}])
    :ets.select_delete(@tickets, [{{{:"$1", :_}, :_, :_}, [{:is_binary, :"$1"}], [true]}])
    :ets.select_delete(@urls, [{{:"$1", :_}, [{:not, {:is_pid, {:element, 1, :"$1"}}}], [true]}])
    {:reply, :ok, empty()}
  end

  def handle_call({:reset_owner, owner}, _from, state) do
    :ets.match_delete(@boards, {{owner, :_}, :_})
    :ets.match_delete(@tickets, {{{owner, :_}, :_}, :_, :_})
    :ets.match_delete(@urls, {{owner, :_, :_, :_}, :_})
    {:reply, :ok, state}
  end

  def handle_call({:seed, nil, %{path: path} = entry, tickets}, _from, state) do
    previous = board(path)
    position = if previous, do: previous.position, else: length(boards())
    entry = seed_entry(entry, position)
    deletes = Map.keys(by_id(path)) -- Enum.map(tickets, & &1["id"])
    replace(entry, tickets, deletes, %{})
    notify_state(previous, entry)
    {:reply, :ok, %{state | configured: config()}}
  end

  def handle_call({:seed, owner, %{path: path} = entry, tickets}, _from, state)
      when is_pid(owner) do
    tkey = {owner, path}
    existing = :ets.match_object(@boards, {{owner, :_}, :_})

    previous_board = :proplists.get_value(tkey, existing, nil)
    position = if previous_board, do: previous_board.position, else: length(existing)

    entry = seed_entry(entry, position)

    :ets.match_delete(@urls, {{owner, path, :_, :_}, :_})

    previous =
      @tickets
      |> :ets.match_object({{tkey, :_}, :_, :_})
      |> Map.new(fn {{_, id}, ticket, _marker} -> {id, ticket} end)

    current =
      tickets
      |> Enum.reduce(%{}, fn ticket, acc ->
        idx = indexed(ticket)
        Map.put(acc, idx["id"], idx)
      end)
      |> relationships()

    deletes = Map.keys(previous) -- Map.keys(current)
    counts = Enum.frequencies_by(current, fn {_id, ticket} -> ticket["status"] end)

    label_counts =
      current |> Enum.flat_map(fn {_id, ticket} -> ticket["labels"] end) |> Enum.frequencies()

    entry = %{
      entry
      | pending_deletes: %{},
        counts: counts,
        label_counts: label_counts,
        labels: Map.keys(label_counts)
    }

    changed =
      for {id, ticket} <- current, previous[id] != ticket do
        :ets.insert(@tickets, {{tkey, id}, ticket, nil})
        id
      end

    for id <- deletes, do: :ets.delete(@tickets, {tkey, id})
    :ets.insert(@boards, {tkey, entry})
    notify_state(previous_board, entry)

    case changed ++ deletes do
      [] -> :ok
      ids -> notify({:bw_tickets_changed, path, Enum.sort(ids), entry.sha})
    end

    {:reply, :ok, state}
  end

  def handle_call({:cache_test_url, key, result}, _from, state) do
    :ets.insert(@urls, {key, result})
    {:reply, :ok, state}
  end

  def handle_call({:url_epoch, path}, _from, state) do
    epoch =
      unless MapSet.member?(state.syncing, path) do
        key = {path}

        case :ets.lookup(@urls, key) do
          [{^key, epoch}] ->
            epoch

          [] ->
            epoch = make_ref()
            :ets.insert(@urls, {key, epoch})
            epoch
        end
      end

    {:reply, epoch, state}
  end

  def handle_call({:cache_url, {path, _, _} = key, epoch, result}, _from, state) do
    if :ets.lookup(@urls, {path}) == [{{path}, epoch}], do: :ets.insert(@urls, {key, result})
    {:reply, :ok, state}
  end

  def handle_call({:marker, key, at, marker}, _from, state) do
    case :ets.lookup(@tickets, key) do
      [{^key, %{"updated_at" => ^at} = ticket, _}] ->
        :ets.insert(@tickets, {key, ticket, {at, marker}})

      _ ->
        :ok
    end

    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_cast({:check, :tick}, state) do
    state = %{state | tick: state.tick + 1}
    {:noreply, state |> registry() |> check_all({:tick, state.tick})}
  end

  def handle_cast({:check, :retry_failed}, state),
    do: {:noreply, state |> registry() |> check_all(:retry_failed)}

  @impl GenServer
  def handle_info({:ledger_changed, _change}, state) do
    {:noreply, state |> registry(true) |> check_all(:warm) |> reply_to_active()}
  end

  def handle_info({ref, result}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish(state, ref, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    {:noreply, finish(state, ref, {:error, "The board export stopped. Try again."})}
  end

  defp config, do: Ontic.Env.get(Bw, [])[:boards] || []

  defp registry(state, changed? \\ false) do
    configured = config()

    if changed? or configured != state.configured,
      do: install_registry(state, configured, Boards.entries()),
      else: state
  rescue
    _error in [DBConnection.ConnectionError, DBConnection.OwnershipError] ->
      # Keep serving the cache. The next check can retry the registry read.
      %{state | configured: nil}
  end

  defp install_registry(state, configured, entries) do
    paths = MapSet.new(entries, & &1.path)

    state =
      Enum.reduce(boards(), state, fn entry, state ->
        if MapSet.member?(paths, entry.path), do: state, else: remove(state, entry)
      end)

    for {entry, position} <- Enum.with_index(entries) do
      previous = board(entry.path)
      current = previous || defaults(entry, position)
      syncing? = MapSet.member?(state.syncing, entry.path)
      current = Map.merge(current, Map.merge(entry, %{position: position, syncing?: syncing?}))
      put_board(current)
      notify_state(previous, current)
    end

    %{state | configured: configured}
  end

  defp seed_entry(entry, position) do
    name = Path.basename(entry.path)

    %{slug: name, name: name}
    |> Map.merge(entry)
    |> defaults(position)
    |> Map.merge(%{state: :ready, seeded?: true, position: position})
  end

  defp defaults(entry, position) do
    Map.merge(
      %{
        position: position,
        state: :cold,
        sha: nil,
        error: nil,
        active_error: nil,
        retry: nil,
        checked_at: nil,
        syncing?: false,
        dirty?: false,
        counts: %{},
        labels: [],
        label_counts: %{},
        pending_deletes: %{}
      },
      entry
    )
  end

  defp remove(state, entry) do
    {job, jobs} = Map.pop(state.jobs, entry.path)
    if job, do: stop(job)
    clear_urls(entry.path)
    :ets.delete(@boards, entry.path)
    :ets.match_delete(@tickets, {{entry.path, :_}, :_, :_})
    notify({:bw_board_state, entry.path, :missing})
    %{state | jobs: jobs, checks: Map.delete(state.checks, entry.path)}
  end

  defp stop(job), do: Task.shutdown(job.task, :brutal_kill)

  defp restart_closed(state, stale) do
    Enum.reduce(stale, state, fn {path, sha}, state ->
      case {board(path), state.jobs[path]} do
        {%{sha: ^sha, syncing?: false} = entry, %{stage: :closed} = job} ->
          stop(job)
          start(%{state | jobs: Map.delete(state.jobs, path)}, entry, :active, :reload)

        _ ->
          state
      end
    end)
  end

  defguardp retries_failed_read(mode, entry)
            when (mode == :refresh and not is_nil(entry.active_error)) or
                   (mode == :retry_failed and entry.state == :error)

  defp check_all(state, mode) do
    Enum.reduce(boards(), state, fn entry, state ->
      case {mode, state.jobs[entry.path]} do
        {{:tick, _}, %{}} when not entry.syncing? ->
          %{state | checks: Map.put(state.checks, entry.path, mode)}

        {mode, %{stage: :active, mode: running} = job}
        when running != mode and retries_failed_read(mode, entry) and not entry.syncing? ->
          %{state | jobs: Map.put(state.jobs, entry.path, %{job | retry_on_backoff: mode})}

        _ ->
          start(state, entry, :active, mode)
      end
    end)
  end

  defp next_check(state, path) do
    if Map.has_key?(state.jobs, path) do
      state
    else
      case Map.pop(state.checks, path) do
        {nil, _} -> state
        {mode, checks} -> start(%{state | checks: checks}, board(path), :active, mode)
      end
    end
  end

  defp reload(state, path) do
    if Map.has_key?(state.jobs, path),
      do: dirty(state, path),
      else: start(state, board(path), :active, :reload)
  end

  defp dirty(state, path) do
    entry = board(path)
    put_board(%{entry | dirty?: true})
    state
  end

  defp start(state, %{syncing?: true}, _stage, _mode), do: state
  defp start(state, %{seeded?: true}, _stage, _mode), do: state

  defp start(state, entry, stage, mode) do
    if Map.has_key?(state.jobs, entry.path) do
      state
    else
      entry = %{entry | dirty?: false}

      entry =
        if stage == :active and (mode == :reload or retries_failed_read(mode, entry)),
          do: %{entry | retry: nil},
          else: entry

      put_board(entry)
      task = Task.Supervisor.async_nolink(BoardTasks, fn -> load(entry, stage, mode) end)
      job = %{task: task, stage: stage, mode: mode, retry_on_backoff: nil}
      %{state | jobs: Map.put(state.jobs, entry.path, job)}
    end
  end

  defp load(entry, stage, mode) do
    case Boards.head_sha(entry.path) do
      {:ok, sha} ->
        load_at(entry, stage, mode, sha)

      {:error, reason} ->
        if backing_off?(entry, nil), do: :backing_off, else: {:error, reason, nil}

      :missing ->
        :missing
    end
  rescue
    error -> {:error, "bw failed: #{Exception.message(error)}"}
  end

  defp load_at(entry, stage, mode, sha) do
    cond do
      stage == :closed and sha != entry.sha ->
        :stale

      stage == :active and backing_off?(entry, sha) ->
        :backing_off

      stage == :active and unchanged?(entry, sha, mode) ->
        :unchanged

      true ->
        result = export(entry.path, stage)

        case {Boards.head_sha(entry.path), result} do
          {{:ok, ^sha}, {:ok, tickets}} -> {:loaded, sha, tickets}
          {{:ok, ^sha}, {:error, reason}} -> {:error, reason, sha}
          _ -> :stale
        end
    end
  end

  defp backing_off?(%{retry: %{sha: sha, until: until}}, sha),
    do: System.monotonic_time(:millisecond) < until

  defp backing_off?(_entry, _sha), do: false

  defp unchanged?(entry, sha, mode) do
    entry.state == :ready and sha == entry.sha and mode != :reload and
      (not match?({:tick, _}, mode) or map_size(entry.pending_deletes) == 0)
  end

  defp export(path, :active) do
    @active
    |> Task.async_stream(&export_status(path, &1),
      timeout: :infinity,
      max_concurrency: length(@active)
    )
    |> Enum.reduce_while({:ok, []}, fn
      {:ok, {:ok, tickets}}, {:ok, found} -> {:cont, {:ok, tickets ++ found}}
      {:ok, {:error, _} = error}, _ -> {:halt, error}
    end)
  end

  defp export(path, :closed), do: export_status(path, "closed")

  defp export_status(path, status) do
    Bw.export_registered(path, status)
  rescue
    error -> {:error, "bw failed: #{Exception.message(error)}"}
  end

  defp finish(state, ref, result) do
    case Enum.find(state.jobs, fn {_path, job} -> job.task.ref == ref end) do
      {path, job} ->
        entry = board(path)
        state = %{state | jobs: Map.delete(state.jobs, path)}
        state |> accept(entry, job, result) |> reply_to_active() |> next_check(path)

      nil ->
        state
    end
  end

  defp accept(state, %{syncing?: true}, _job, _result), do: state

  defp accept(state, entry, _job, result) when entry.dirty? or result == :stale,
    do: start(state, entry, :active, :reload)

  defp accept(state, entry, job, {:error, reason}),
    do: accept(state, entry, job, {:error, reason, entry.sha})

  defp accept(state, entry, %{stage: stage}, {:error, reason, sha}) do
    active_error = if stage == :active or missing_active?(entry), do: reason

    step =
      case entry.retry do
        %{sha: ^sha, step: step} -> min(step + 1, length(@retry_delays) - 1)
        _ -> 0
      end

    if sha && sha != entry.sha && sha != get_in(entry.retry, [:sha]), do: clear_urls(entry.path)

    retry = %{
      sha: sha,
      step: step,
      until: System.monotonic_time(:millisecond) + Enum.at(@retry_delays, step)
    }

    save_state(entry, %{state: :error, error: reason, active_error: active_error, retry: retry})
    state
  end

  defp accept(state, entry, _job, :missing) do
    current = %{entry | sha: nil, state: :missing, error: nil, active_error: nil, retry: nil}
    replace(current, [], Map.keys(by_id(entry.path)), %{})
    notify_state(entry, current)
    state
  end

  defp accept(state, _entry, _job, :unchanged), do: state

  defp accept(state, entry, %{retry_on_backoff: mode}, :backing_off) when not is_nil(mode),
    do: start(state, entry, :active, mode)

  defp accept(state, _entry, _job, :backing_off), do: state

  defp accept(state, entry, job, {:loaded, sha, tickets}) do
    incoming = MapSet.new(tickets, & &1["id"])

    pending =
      for {id, ticket} <- by_id(entry.path),
          ticket["status"] == "closed" == (job.stage == :closed),
          not MapSet.member?(incoming, id),
          reduce: Map.drop(entry.pending_deletes, MapSet.to_list(incoming)) do
        pending -> Map.put_new(pending, id, state.tick)
      end

    # Check both exports before evicting anything. A ticket moving between
    # statuses can be absent from one export and present in the other.
    deletes =
      case {job.stage, job.mode} do
        {:closed, {:tick, tick}} -> for {id, seen} <- pending, seen < tick, do: id
        _ -> []
      end

    current = %{
      entry
      | sha: sha,
        state: if(job.stage == :active, do: :active_ready, else: :ready),
        error: nil,
        active_error: nil,
        checked_at: DateTime.utc_now(),
        retry: if(job.stage == :active and match?(%{sha: ^sha}, entry.retry), do: entry.retry)
    }

    replace(current, tickets, deletes, Map.drop(pending, deletes))
    notify_state(entry, current)

    if job.stage == :active, do: start(state, board(entry.path), :closed, job.mode), else: state
  end

  defp reply_to_active(state) do
    if Enum.any?(state.jobs, fn {path, job} ->
         job.stage == :active or missing_active?(board(path))
       end) do
      state
    else
      Enum.each(state.callers, &GenServer.reply(&1, :ok))
      %{state | callers: []}
    end
  end

  defp missing_active?(entry) do
    Enum.any?(entry.pending_deletes, fn {id, _tick} ->
      match?(%{"status" => status} when status in @active, raw_ticket(entry.path, id))
    end)
  end

  defp apply_delta(state, entry, {:ok, old_sha}, {:ok, new_sha}, tickets, deletes)
       when entry.sha == old_sha and entry.state in [:active_ready, :ready] do
    if tickets != [] or deletes != [] or old_sha == new_sha do
      pending = Map.drop(entry.pending_deletes, deletes ++ Enum.map(tickets, & &1["id"]))
      patch(%{entry | sha: new_sha, pending_deletes: pending}, tickets, deletes)

      if old_sha != new_sha and Map.has_key?(state.jobs, entry.path),
        do: dirty(state, entry.path),
        else: state
    else
      reload(state, entry.path)
    end
  end

  defp apply_delta(state, _entry, same, same, [], []), do: state

  defp apply_delta(state, entry, _before, _after, _tickets, _deletes),
    do: reload(state, entry.path)

  defp replace(entry, tickets, deletes, pending) do
    previous = by_id(entry.path)

    current =
      Enum.reduce(tickets, Map.drop(previous, deletes), fn ticket, rows ->
        Map.put(rows, ticket["id"], indexed(ticket))
      end)
      |> relationships()

    counts = Enum.frequencies_by(current, fn {_id, ticket} -> ticket["status"] end)

    label_counts =
      current |> Enum.flat_map(fn {_id, ticket} -> ticket["labels"] end) |> Enum.frequencies()

    entry = %{entry | pending_deletes: pending, counts: counts, label_counts: label_counts}
    publish(entry, previous, current, deletes)
  end

  defp patch(entry, tickets, deletes) do
    before = Map.new(deletes ++ Enum.map(tickets, & &1["id"]), &{&1, raw_ticket(entry.path, &1)})

    updates =
      Map.new(tickets, fn raw ->
        id = raw["id"]
        ticket = indexed(raw)
        {id, Map.put(ticket, "children", before[id]["children"] || [])}
      end)

    {previous, current} =
      Enum.reduce(before, {before, updates}, fn {id, was}, patch ->
        move_child(patch, entry.path, id, was["parent"], updates[id]["parent"])
      end)

    {counts, label_counts} =
      Enum.reduce(before, {entry.counts, entry.label_counts}, fn {id, was}, {counts, labels} ->
        now = updates[id]

        {counts |> adjust(List.wrap(was["status"]), -1) |> adjust(List.wrap(now["status"]), 1),
         labels |> adjust(was["labels"] || [], -1) |> adjust(now["labels"] || [], 1)}
      end)

    publish(%{entry | counts: counts, label_counts: label_counts}, previous, current, deletes)
  end

  defp move_child(patch, _path, _id, parent, parent), do: patch

  defp move_child(patch, path, id, old_parent, new_parent) do
    patch
    |> edit_children(path, old_parent, &List.delete(&1, id))
    |> edit_children(path, new_parent, &Enum.sort(Enum.uniq([id | &1])))
  end

  defp edit_children(patch, _path, nil, _edit), do: patch

  defp edit_children({previous, current} = patch, path, parent, edit) do
    before = Map.get_lazy(previous, parent, fn -> raw_ticket(path, parent) end)

    # A parent absent from the update map may have been deleted by this write.
    ticket = Map.get(current, parent, if(Map.has_key?(previous, parent), do: nil, else: before))

    if ticket do
      {Map.put(previous, parent, before),
       Map.put(current, parent, Map.update!(ticket, "children", edit))}
    else
      patch
    end
  end

  defp adjust(counts, keys, amount) do
    Enum.reduce(keys, counts, fn key, counts ->
      case Map.get(counts, key, 0) + amount do
        0 -> Map.delete(counts, key)
        count -> Map.put(counts, key, count)
      end
    end)
  end

  defp publish(entry, previous, current, deletes) do
    changed =
      for {id, ticket} <- current, previous[id] != ticket do
        marker = marker_for(entry.path, id, ticket["updated_at"])
        :ets.insert(@tickets, {{entry.path, id}, ticket, marker})
        id
      end

    for id <- deletes, do: :ets.delete(@tickets, {entry.path, id})
    put_board(%{entry | labels: Map.keys(entry.label_counts)})

    case changed ++ deletes do
      [] -> :ok
      ids -> notify({:bw_tickets_changed, entry.path, Enum.sort(ids), entry.sha})
    end
  end

  defp relationships(tickets) do
    children =
      tickets
      |> Enum.filter(fn {_id, ticket} -> is_binary(ticket["parent"]) end)
      |> Enum.group_by(fn {_id, ticket} -> ticket["parent"] end, &elem(&1, 0))

    blocks =
      for {id, ticket} <- tickets, blocker <- ticket["blocker_ids"], reduce: %{} do
        blocks -> Map.update(blocks, blocker, [id], &[id | &1])
      end

    Map.new(tickets, fn {id, ticket} ->
      {id,
       ticket
       |> Map.put("children", Enum.sort(Map.get(children, id, [])))
       |> Map.put(
         "blocks",
         Enum.sort(Enum.uniq(Map.get(blocks, id, []) ++ ticket["reported_blocks"]))
       )}
    end)
  end

  defp indexed(raw) do
    ticket = Normalize.ticket(raw)
    snippet = String.slice(ticket["description"] || ticket["snippet"] || "", 0, 200)
    closed? = ticket["status"] == "closed"

    blockers =
      for %{"type" => "blocks", "depends_on_id" => blocker} <- ticket["dependencies"] || [],
          do: blocker

    ticket =
      ticket
      |> Map.put("snippet", snippet)
      |> Map.put(
        "search_text",
        String.downcase(Enum.join([ticket["id"], ticket["title"], snippet], " "))
      )
      |> Map.put("comment_count", raw["comment_count"] || length(ticket["comments"]))
      |> Map.put("labels", ticket["labels"] || [])
      |> Map.put("blocker_ids", blockers ++ (ticket["blocked_by"] || []))
      |> Map.put("blocked_by", ticket["blocked_by"] || [])
      |> Map.put("blocks", ticket["blocks"] || [])
      |> Map.put("reported_blocks", ticket["blocks"] || [])
      |> Map.put("body_loaded?", not closed?)

    if closed? do
      ticket
      |> Map.take(
        ~w(id title status type priority labels parent due defer_until assignee
                     created updated_at closed_at close_reason snippet search_text comment_count body_loaded? blocker_ids blocked_by blocks reported_blocks)
      )
      |> Map.merge(%{"description" => nil, "comments" => nil})
    else
      ticket
    end
  end

  defp marker_for(path, id, at) do
    if marker = cached_marker(path, id, at), do: {at, marker}
  end

  defp rows(path), do: :ets.match_object(@tickets, {{board_key(path), :_}, :_, :_})
  defp by_id(path), do: Map.new(rows(path), fn {{_, id}, ticket, _marker} -> {id, ticket} end)

  defp put_board(entry) do
    case board(entry.path) do
      %{sha: sha} when sha == entry.sha -> :ok
      _ -> clear_urls(entry.path)
    end

    :ets.insert(@boards, {entry.path, entry})
  end

  defp clear_urls(path) do
    :ets.delete(@urls, {path})
    :ets.match_delete(@urls, {{path, :_, :_}, :_})
  end

  defp save_state(entry, updates) do
    current = Map.merge(entry, updates)
    put_board(current)

    notify_state(entry, current)
  end

  defp notify_state(entry, current) do
    fields = [:domain, :slug, :position, :state, :active_error]

    if is_nil(entry) or Map.take(entry, fields) != Map.take(current, fields) do
      notify({:bw_board_state, current.path, current.state})
    end
  end

  defp notify(event), do: Phoenix.PubSub.broadcast(Ontic.PubSub, @topic, event)
end
