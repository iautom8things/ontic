defmodule Ontic.Ops.Capacity.CpuSup do
  @moduledoc """
  The CPU counts of macOS, where no file holds them, from Erlang's `:cpu_sup` and
  its small helper program.

  `:cpu_sup` answers what share of the time since the last call of the same process
  was busy, and nonsense when that was a moment ago. So this process is the only one
  that calls it. It turns the shares into counts that only grow, as Linux has them,
  and answers the last ones when asked again within a second.

  The first question starts it. It ends itself, and the helper with it, when nobody
  asks for a while, as after the last machine is unlinked. If the helper dies this
  process dies too, and the next question starts both again.
  """
  use GenServer

  @timeout to_timeout(second: 1)
  @apart_ms 1_000
  @idle_ms to_timeout(minute: 2)

  @type counts :: [{non_neg_integer(), non_neg_integer()}]

  @doc """
  Each core's {busy, all} counts since the first question, in the order of the
  cores, or nil. Tests give `:name`, `:util` and `:now`.
  """
  @spec ticks(keyword()) :: counts() | nil
  def ticks(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)

    with nil <- GenServer.whereis(name),
         {:error, _reason} <- GenServer.start(__MODULE__, opts, name: name, timeout: @timeout) do
      nil
    else
      _running -> GenServer.call(name, :ticks, @timeout)
    end
  end

  @impl GenServer
  def init(opts) do
    unless opts[:util], do: {:ok, _pid} = :cpu_sup.start_link()

    state = %{
      util: opts[:util] || fn -> :cpu_sup.util([:per_cpu]) end,
      now: opts[:now] || fn -> System.monotonic_time(:millisecond) end,
      real?: opts[:util] == nil,
      at: nil,
      counts: nil
    }

    # The first answer is about the time since the boot, so it only starts the count.
    case state.util.() do
      [_ | _] = cores ->
        {:ok, %{state | at: state.now.(), counts: Enum.map(cores, fn _ -> {0, 0} end)}}

      _none ->
        {:stop, :no_counts}
    end
  end

  @impl GenServer
  def handle_call(:ticks, _from, state) do
    now = state.now.()
    state = if now - state.at < @apart_ms, do: state, else: count(state, now)
    {:reply, state.counts, state, @idle_ms}
  end

  @impl GenServer
  def handle_info(:timeout, state), do: {:stop, :normal, state}
  def handle_info(_late, state), do: {:noreply, state, @idle_ms}

  @impl GenServer
  def terminate(_reason, %{real?: true}), do: :cpu_sup.stop()
  def terminate(_reason, _state), do: :ok

  # A core that came or went fails the match, and the count starts again.
  defp count(state, now) do
    cores = Enum.sort(state.util.())
    true = length(cores) == length(state.counts)
    passed = now - state.at

    counts =
      Enum.zip_with(cores, state.counts, fn {_core, percent, _free, _}, {busy, all} ->
        {busy + round(percent * passed), all + 100 * passed}
      end)

    %{state | at: now, counts: counts}
  end
end
