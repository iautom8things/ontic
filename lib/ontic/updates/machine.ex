defmodule Ontic.Updates.Machine do
  @moduledoc """
  What this machine's updater last said (`Ontic.Updates.Updater`), for the
  Machines page, Settings and Home (ontic.web.shell.req.machine_updates).

  It asks once a minute, and every few seconds while a page watches it or an
  update is under way. A change goes out on `Ontic.Updates.topic/0` as
  `{:machine_update, status}`. `status/0` is nil on a machine without an
  updater, where `Ontic.Updates` does the work.

  `run/1` is for the owner's own taps. No tool and no agent route calls it.
  """
  use GenServer

  alias Ontic.Attention
  alias Ontic.Updates.Updater

  @idle to_timeout(minute: 1)
  @watched to_timeout(second: 10)
  @busy to_timeout(second: 3)
  # With automatic updates off nothing else looks for a new build.
  @look to_timeout(hour: 6)

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  defp server, do: Ontic.Env.get(:updates_machine, __MODULE__)

  @doc "What the updater last said, or nil without one."
  @spec status() :: Updater.status() | nil
  def status, do: GenServer.call(server(), :status)

  @doc "As `status/0`, and asks more often until the calling page is gone."
  @spec watch() :: Updater.status() | nil
  def watch, do: GenServer.call(server(), :watch)

  @doc """
  Asks the updater for `action` and answers once it took it. An approval holds
  only for the commit that waits at this moment.
  """
  @spec run(Updater.action()) :: {:ok, Updater.status()} | {:error, term()}
  def run(action) do
    with {:ok, status} <- Updater.status(),
         :ok <- still_waits(action, status),
         :ok <- Updater.run(action),
         {:ok, status} <- Updater.status() do
      :ok = GenServer.call(server(), {:put, status})
      {:ok, status}
    end
  end

  defp still_waits({:approve, commit}, %{waiting: %{why: :approval, commit: commit}}), do: :ok
  defp still_waits({:approve, _commit}, _status), do: {:error, :changed}
  defp still_waits(_action, _status), do: :ok

  @impl GenServer
  def init(opts) do
    Ontic.Env.adopt_callers(opts[:callers])
    # A server from a checkout does no background work, but asks an updater it was given.
    if opts[:background] || System.get_env("ONTIC_UPDATER"), do: send(self(), :ask)

    {:ok,
     %{
       status: nil,
       topic: Ontic.Updates.topic(),
       viewers: MapSet.new(),
       task: nil,
       timer: nil,
       looked: now()
     }}
  end

  @impl GenServer
  def handle_call(:status, _from, state), do: {:reply, state.status, state}

  def handle_call({:put, status}, _from, state),
    do: {:reply, :ok, state |> put(status) |> later()}

  def handle_call(:watch, {pid, _tag}, state) do
    if state.status && MapSet.size(state.viewers) == 0, do: send(self(), :ask)
    {:reply, state.status, update_in(state.viewers, &MapSet.put(&1, Process.monitor(pid)))}
  end

  @impl GenServer
  def handle_info(:ask, %{task: nil} = state) do
    look? = match?(%{automatic: :off, work: nil}, state.status) and now() - state.looked >= @look

    task =
      Task.Supervisor.async_nolink(Ontic.Updates.Tasks, fn ->
        if look?, do: Updater.run(:check)
        Updater.status()
      end)

    {:noreply, %{state | task: task.ref, looked: if(look?, do: now(), else: state.looked)}}
  end

  def handle_info({ref, answer}, %{task: ref} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, answered(state, answer)}
  end

  def handle_info({:DOWN, ref, _, _, _}, %{task: ref} = state),
    do: {:noreply, answered(state, {:error, :stopped})}

  def handle_info({:DOWN, ref, _, _, _}, state),
    do: {:noreply, update_in(state.viewers, &MapSet.delete(&1, ref))}

  def handle_info(_message, state), do: {:noreply, state}

  # One bad answer keeps the last good one.
  defp answered(state, answer) do
    state = %{state | task: nil}

    case answer do
      {:ok, status} -> state |> put(status) |> later()
      _error -> later(state)
    end
  end

  defp later(%{timer: timer} = state) do
    if timer, do: Process.cancel_timer(timer)
    %{state | timer: Process.send_after(self(), :ask, pace(state))}
  end

  defp pace(%{status: nil}), do: @idle
  defp pace(%{status: %{work: work}}) when work != nil, do: @busy
  defp pace(%{viewers: viewers}), do: if(MapSet.size(viewers) > 0, do: @watched, else: @idle)

  defp put(%{status: status} = state, status), do: state

  defp put(state, status) do
    Phoenix.PubSub.broadcast(Ontic.PubSub, state.topic, {:machine_update, status})
    if needs_owner(status) != needs_owner(state.status), do: Attention.broadcast()
    %{state | status: status}
  end

  defp needs_owner(nil), do: nil

  defp needs_owner(status) do
    {match?(%{why: :approval}, status.waiting) && status.waiting.commit,
     match?(%{ok: false}, status.last) && status.last.at}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
