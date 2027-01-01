defmodule Ontic.Usage.Filler do
  @moduledoc """
  Counts the turns from before `usage_entries` once (`Ontic.Usage.Entries.fill/1`), in
  small steps after the start, so no step holds the database for long. A restart only
  stops it: the next start goes on with the turns that are left. With none left it ends.
  """
  use GenServer, restart: :transient

  require Logger

  alias Ontic.Usage.Entries

  @start_ms to_timeout(second: 30)
  @pause_ms 250
  @retry_ms to_timeout(minute: 5)

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts)

  @impl GenServer
  def init(opts) do
    {:ok, %{pause: opts[:pause_ms] || @pause_ms}, {:continue, opts[:start_ms] || @start_ms}}
  end

  @impl GenServer
  def handle_continue(wait, state), do: again(wait, state)

  @impl GenServer
  def handle_info(:step, state) do
    case Entries.fill() do
      0 -> {:stop, :normal, state}
      _more -> again(state.pause, state)
    end
  rescue
    # A busy or unreachable database must not stop anything else.
    error ->
      Logger.warning("Old turns wait to be counted: #{Exception.message(error)}")
      again(@retry_ms, state)
  end

  defp again(ms, state) do
    Process.send_after(self(), :step, ms)
    {:noreply, state}
  end
end
