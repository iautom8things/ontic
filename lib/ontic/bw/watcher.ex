defmodule Ontic.Bw.Watcher do
  @moduledoc "Checks beadwork refs while Ontic has a viewer and refreshes Home on ticket changes."

  use GenServer

  alias Ontic.{Attention, Presence}
  alias Ontic.Attention.Bw, as: AttentionBw
  alias Ontic.Bw.{BoardTasks, Store}

  @interval to_timeout(second: 5)

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Checks for board changes now when a signed-in page is connected."
  def check_now, do: GenServer.cast(__MODULE__, :check)

  @impl GenServer
  def init(nil) do
    Phoenix.PubSub.subscribe(Ontic.PubSub, "bw:tickets")
    Store.warm()
    schedule()
    {:ok, %{attention: nil, dirty?: false}}
  end

  @impl GenServer
  def handle_cast(:check, state) do
    poll_if_connected()
    {:noreply, state}
  end

  @impl GenServer
  def handle_info(:tick, state) do
    poll_if_connected()
    schedule()
    {:noreply, state}
  end

  def handle_info({:bw_tickets_changed, path, ids, _sha}, state) do
    changed? =
      state.attention != nil or Attention.bw_read_in_progress?() or
        Enum.any?(ids, &AttentionBw.waiting?(Store.get_detail(path, &1))) or
        Enum.any?(Attention.Store.get(:bw).items, &(&1.board == path and touched?(&1, ids)))

    {:noreply, if(changed?, do: refresh(state), else: state)}
  end

  def handle_info({:bw_board_state, path, status}, state) do
    refresh? =
      case status do
        :error ->
          match?(%{active_error: error} when is_binary(error), Store.board(path))

        :missing ->
          Enum.any?(Attention.Store.get(:bw).items, &(&1.board == path)) or
            source_failed?() or state.attention != nil or Attention.bw_read_in_progress?()

        :active_ready ->
          source_failed?()

        :ready ->
          false

        :cold ->
          Enum.any?(Attention.Store.get(:bw).items, &(&1.board == path)) or
            state.attention != nil or Attention.bw_read_in_progress?()

        _other ->
          false
      end

    {:noreply, if(refresh?, do: refresh(state), else: state)}
  end

  def handle_info({ref, _result}, %{attention: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, finished(state)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{attention: %{ref: ref}} = state),
    do: {:noreply, finished(state)}

  # A blocker that closes can bring its ticket back to Home.
  defp touched?(ticket, ids), do: Enum.any?([ticket.id | ticket.blockers], &(&1 in ids))

  defp source_failed?, do: match?({_, _}, Attention.Store.get(:bw).status)

  defp refresh(%{attention: nil} = state) do
    task = Task.Supervisor.async_nolink(BoardTasks, &Attention.refresh_bw_from_store/0)
    %{state | attention: task, dirty?: false}
  end

  defp refresh(state), do: %{state | dirty?: true}

  defp finished(state) do
    state = %{state | attention: nil}
    if state.dirty?, do: refresh(state), else: state
  end

  defp poll_if_connected do
    if Presence.connected?(), do: Store.poll()
  end

  defp schedule, do: Process.send_after(self(), :tick, @interval)
end
