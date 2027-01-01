defmodule Ontic.Fleet.Copies.Runner do
  @moduledoc """
  When the machine that keeps the copies takes what is new on a temporary one
  (ontic.platform.copy_runs). `Ontic.Fleet.Copies.Run` does one run.

  A run starts when the link opens, when that machine says over its event stream that there is
  something new (the event `copies`, about 10 seconds after a turn ended), and once an hour. One
  goes at a time. One that fails is a line in the log and starts again after a minute, then
  after two, four and so on up to an hour.

  A run that has more to take starts again at once, after those of other machines. A file
  that could not be copied is left out until the next hour or until the link opens again. After
  20 of them on one machine, the rest waits as long.

  With a machine whose copies are not kept here, a run takes only what was used there
  (`Ontic.Usage.Linked`).
  """
  use GenServer

  require Logger

  alias Ontic.Fleet.{Peer, Protocol, Store}
  alias Ontic.Fleet.Copies.Run

  # The snapshot that says what the other machine can do comes right after its stream.
  @settle_ms to_timeout(second: 2)
  @hourly_ms to_timeout(hour: 1)
  @again_ms to_timeout(minute: 1)
  @most_held 20
  @tasks __MODULE__.Tasks

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "What the application starts."
  @spec children() :: [{module(), term()} | module()]
  def children, do: [{Task.Supervisor, name: @tasks}, Ontic.Fleet.Copies.Check, __MODULE__]

  @doc "The machine `name` said that it has something new."
  @spec told(String.t(), GenServer.server()) :: :ok
  def told(name, runner \\ __MODULE__), do: GenServer.cast(runner, {:due, name, 0})

  @doc "The event stream of `name` opened, also after a restart too short to read as offline."
  @spec opened(String.t(), GenServer.server()) :: :ok
  def opened(name, runner \\ __MODULE__), do: GenServer.cast(runner, {:opened, name})

  @doc """
  How this machine's copies of `name` stand: whether it copies now, when it last had all there was
  since Ontic started, and how many files it left out.
  """
  @spec standing(String.t(), GenServer.server()) ::
          %{running?: boolean(), at: DateTime.t() | nil, held: non_neg_integer()}
  def standing(name, runner \\ __MODULE__) do
    GenServer.call(runner, {:standing, name})
  catch
    :exit, _not_running -> %{running?: false, at: nil, held: 0}
  end

  ## Server

  @impl GenServer
  def init(opts) do
    Ontic.Env.adopt_callers(Keyword.get(opts, :callers, []))
    Phoenix.PubSub.subscribe(Ontic.PubSub, Peer.topic())
    hourly()

    state = %{
      online: MapSet.new(),
      due: %{},
      wanted: [],
      task: nil,
      name: nil,
      failed: %{},
      held: %{},
      done: %{}
    }

    {:ok, links(state)}
  end

  @impl GenServer
  def handle_cast({:due, name, wait}, state), do: {:noreply, due(state, name, wait)}
  def handle_cast({:opened, name}, state), do: {:noreply, open(name, state)}

  @impl GenServer
  def handle_call({:standing, name}, _from, state) do
    running? = (state.task != nil and state.name == name) or name in state.wanted
    held = length(Map.get(state.held, name, []))
    {:reply, %{running?: running?, at: state.done[name], held: held}, state}
  end

  @impl GenServer
  def handle_info({:fleet_changed, _name, :load}, state), do: {:noreply, state}
  def handle_info({:fleet_changed, _name, _kind}, state), do: {:noreply, links(state)}

  def handle_info(:hourly, state) do
    hourly()
    {:noreply, Enum.reduce(state.online, %{state | held: %{}}, &due(&2, &1, 0))}
  end

  def handle_info({:due, name}, state) do
    state = %{state | due: Map.delete(state.due, name), wanted: Enum.uniq(state.wanted ++ [name])}
    {:noreply, next(state)}
  end

  def handle_info({ref, result}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, %{state | task: nil} |> done(state.name, result) |> next()}
  end

  def handle_info({:DOWN, ref, :process, _pid, why}, %{task: %Task{ref: ref}} = state) do
    failed = {:error, "it stopped: " <> Exception.format_exit(why)}
    {:noreply, %{state | task: nil} |> done(state.name, failed) |> next()}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp hourly, do: Process.send_after(self(), :hourly, cfg(:hourly_ms, @hourly_ms))

  # A link that opened is due. One that closed is forgotten, so that it is due when it opens again.
  defp links(state) do
    online =
      for %{status: :online} = peer <- Store.list(),
          asks?(peer),
          into: MapSet.new(),
          do: peer.name

    opened = MapSet.difference(online, state.online)
    Enum.reduce(opened, %{state | online: online}, &open/2)
  end

  # Copies go only over a link that this machine opens. What was used there is a read, which a
  # machine that only connects here answers too.
  defp asks?(peer),
    do:
      (Store.opens?(peer) and Protocol.knows?(peer, :copies)) or
        (peer.enabled and Protocol.knows?(peer, :usage_entries))

  defp open(name, state),
    do: due(%{state | held: Map.delete(state.held, name)}, name, cfg(:settle_ms, @settle_ms))

  # The sooner of two counts.
  defp due(state, name, wait) do
    at = now() + wait

    case state.due[name] do
      {_timer, sooner} when sooner <= at ->
        state

      later ->
        with {timer, _at} <- later, do: Process.cancel_timer(timer)
        put_in(state.due[name], {Process.send_after(self(), {:due, name}, wait), at})
    end
  end

  defp next(%{task: nil, wanted: [name | wanted]} = state) do
    run = cfg(:run, &Run.run/2)
    held = Map.get(state.held, name, [])
    task = Task.Supervisor.async_nolink(@tasks, fn -> run.(name, held) end)
    %{state | task: task, name: name, wanted: wanted}
  end

  defp next(state), do: state

  defp done(state, name, {:error, why}) when is_binary(why) do
    Logger.warning("Could not take the copies of #{name}: #{why}")
    n = Map.get(state.failed, name, 0)
    wait = min(cfg(:again_ms, @again_ms) * Integer.pow(2, min(n, 6)), @hourly_ms)
    due(put_in(state.failed[name], n + 1), name, wait)
  end

  defp done(state, name, {:held, key, why}) do
    Logger.warning("Could not copy the file #{key} of #{name}: #{why}")
    held = [key | Map.get(state.held, name, [])]
    state = put_in(well(state, name).held[name], held)
    if length(held) < @most_held, do: due(state, name, 0), else: state
  end

  defp done(state, name, {:ok, :more}), do: state |> well(name) |> due(name, 0)

  defp done(state, name, {:ok, :done}),
    do: put_in(well(state, name).done[name], DateTime.utc_now())

  defp done(state, name, _skipped), do: well(state, name)

  defp well(state, name), do: %{state | failed: Map.delete(state.failed, name)}

  defp now, do: System.monotonic_time(:millisecond)

  defp cfg(key, default), do: Keyword.get(Ontic.Env.get(__MODULE__, []), key, default)
end
