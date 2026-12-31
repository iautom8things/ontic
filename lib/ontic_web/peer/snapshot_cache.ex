defmodule OnticWeb.Peer.SnapshotCache do
  @moduledoc """
  Lets the linked machines that ask for the same snapshot at the same time share one build
  (ontic.access.req.peer_snapshot_reads). A change here makes all of them read again at once.

  An entry counts only until something changes. Each message on the topics that make a
  machine read again (`OnticWeb.Peer.ReadController.local_topics/0`) bumps a number, and an
  entry holds the number from before it was built. So the read after an event never gets what
  was built before it. After a second an entry is built again anyway, for what no event tells.

  What a snapshot left out (`Ontic.Fleet.SnapshotRest`) is asked for after it, so its pages are kept
  for half a minute, also when something changes meanwhile.

  The key says whose snapshot it is. Without this process every call builds. Options, for
  tests: `:name`, which `config :ontic, OnticWeb.Peer.SnapshotCache, name: name` calls, and
  `:callers`.
  """
  use GenServer

  @keep_ms 1_000
  @wait_ms to_timeout(second: 10)
  @pages_ms to_timeout(second: 30)

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "The entry for `key`, or what `build` answers. Who asks while it is built waits for it."
  @spec fetch(term(), (-> value)) :: value when value: term()
  def fetch(key, build) do
    case claim(key) do
      {:kept, value} ->
        value

      {:build, claim} ->
        built(claim, build)

      :alone ->
        build.()
    end
  end

  @doc "Keeps `pages`, each a name and its JSON, for who gets the snapshot of `key` that names them."
  @spec keep_pages(term(), [{String.t(), String.t()}]) :: :ok
  def keep_pages(_key, []), do: :ok
  def keep_pages(key, pages), do: GenServer.cast(server(), {:pages, key, pages})

  @doc "The page `name` of a snapshot for `key` from the last half minute, or nil."
  @spec page(term(), String.t()) :: String.t() | nil
  def page(key, name) do
    if Process.whereis(server()), do: GenServer.call(server(), {:page, key, name}, @wait_ms)
  catch
    :exit, _slow_or_gone -> nil
  end

  # When it fails the next one that waits tries, and this one tells of it as ever.
  defp built(claim, build) do
    value = build.()
    GenServer.cast(server(), {:built, claim, value})
    value
  catch
    kind, why ->
      GenServer.cast(server(), {:failed, claim})
      :erlang.raise(kind, why, __STACKTRACE__)
  end

  defp claim(key) do
    if Process.whereis(server()),
      do: GenServer.call(server(), {:claim, key}, @wait_ms),
      else: :alone
  catch
    :exit, _slow_or_gone -> :alone
  end

  defp server, do: Ontic.Env.get(__MODULE__, [])[:name] || __MODULE__

  @impl GenServer
  def init(opts) do
    Ontic.Env.adopt_callers(Keyword.get(opts, :callers, []))

    Enum.each(
      OnticWeb.Peer.ReadController.local_topics(),
      &Phoenix.PubSub.subscribe(Ontic.PubSub, &1)
    )

    {:ok, %{number: 0, kept: %{}, builds: %{}, pages: %{}}}
  end

  @impl GenServer
  def handle_call({:claim, key}, from, state) do
    claim = {key, state.number}
    now = now()

    case state do
      %{kept: %{^key => {number, until, value}}, number: number} when now < until ->
        {:reply, {:kept, value}, state}

      %{builds: %{^claim => {ref, waiting}}} ->
        {:noreply, put_in(state.builds[claim], {ref, [from | waiting]})}

      _none ->
        build(state, claim, from)
    end
  end

  def handle_call({:page, key, name}, _from, state) do
    now = now()

    case state.pages do
      %{{^key, ^name} => {until, json}} when now < until -> {:reply, json, state}
      _none -> {:reply, nil, state}
    end
  end

  defp build(state, claim, {pid, _tag}) do
    {:reply, {:build, claim}, put_in(state.builds[claim], {Process.monitor(pid), []})}
  end

  @impl GenServer
  def handle_cast({:built, {key, number} = claim, value}, state) do
    {build, state} = pop_in(state.builds[claim])

    with {ref, waiting} <- build do
      Process.demonitor(ref, [:flush])
      Enum.each(waiting, &GenServer.reply(&1, {:kept, value}))
    end

    now = now()
    kept = Map.filter(state.kept, fn {_key, {_number, until, _value}} -> now < until end)
    # A slow build from before a change is of no use to anybody else.
    kept =
      if number == state.number,
        do: Map.put(kept, key, {number, now + @keep_ms, value}),
        else: kept

    {:noreply, %{state | kept: kept}}
  end

  def handle_cast({:failed, claim}, state), do: {:noreply, next(state, claim)}

  def handle_cast({:pages, key, pages}, state) do
    now = now()
    kept = Map.filter(state.pages, fn {_page, {until, _json}} -> now < until end)
    new = Map.new(pages, fn {name, json} -> {{key, name}, {now + @pages_ms, json}} end)
    {:noreply, %{state | pages: Map.merge(kept, new)}}
  end

  # Its reader went away.
  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, _why}, state) do
    case Enum.find(state.builds, fn {_claim, {build, _waiting}} -> build == ref end) do
      {claim, _build} -> {:noreply, next(state, claim)}
      nil -> {:noreply, state}
    end
  end

  # Each answer says the load anew. The others go out later than an entry is kept, so the read
  # after them never gets one from before them.
  def handle_info({:host_load_changed, _load}, state), do: {:noreply, state}
  def handle_info({:workers, :activity, _worker}, state), do: {:noreply, state}
  def handle_info({:pr_watch_polled, _account, _at}, state), do: {:noreply, state}
  def handle_info({:flow_activity, _run}, state), do: {:noreply, state}
  def handle_info(_change, state), do: {:noreply, %{state | number: state.number + 1}}

  # The first one that waits builds in place of the one that did not.
  defp next(state, claim) do
    {build, state} = pop_in(state.builds[claim])

    with {ref, waiting} <- build do
      Process.demonitor(ref, [:flush])

      case Enum.reverse(waiting) do
        [{pid, _tag} = first | rest] ->
          GenServer.reply(first, {:build, claim})
          put_in(state.builds[claim], {Process.monitor(pid), Enum.reverse(rest)})

        [] ->
          state
      end
    else
      nil -> state
    end
  end

  # What it keeps can be private, so no crash writes it into the log.
  @impl GenServer
  def format_status(status), do: Map.merge(status, %{state: :left_out, message: :left_out})

  defp now, do: System.monotonic_time(:millisecond)
end
