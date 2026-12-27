defmodule Ontic.Fleet.Scheduler.Picks do
  @moduledoc """
  Takes the choices of `Ontic.Fleet.Scheduler` one after another and counts them
  (ontic.workers.scheduler), so several starts in one second spread: the readings
  of a machine show a start only a minute later, and its free places only once it
  runs.

  A pick is one start, by its id, on the machine that is asked for it now. It
  counts against that machine's cores for two minutes and then ends by itself. It
  holds a place there until the machine's own count shows it (`placed/2`), and
  `drop/2` ends it at once. All of it is in memory: a restart forgets at most two
  minutes. With no linked machine nothing is asked or counted.
  """
  use GenServer

  require Logger

  alias Ontic.Fleet.Scheduler

  @keep_ms to_timeout(minute: 2)

  @doc "Options: `:name` and `:now`, a clock in milliseconds of the system time."
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  `Scheduler.choose/3` for the start `id`, with the picks of the last two minutes
  counted in. The first machine of the answer gets the pick. Choosing again for
  the same id moves its pick and adds none. When nobody counts, work stays here.
  """
  @spec choose(GenServer.server(), String.t(), Scheduler.machine(), [Scheduler.machine()], map()) ::
          [{String.t(), String.t()}]
  def choose(server \\ __MODULE__, id, here, linked, start)

  def choose(_server, _id, here, [], start), do: Scheduler.choose(here, [], start)

  def choose(server, id, here, linked, start) do
    GenServer.call(server, {:choose, id, here, linked, start})
  catch
    :exit, _down -> [{here.name, "The other machines could not be compared."}]
  end

  @doc "The start `id` is asked of `name` now, since the machine before it was busy."
  @spec asks(GenServer.server(), String.t(), String.t()) :: :ok
  def asks(server \\ __MODULE__, id, name), do: GenServer.cast(server, {:asks, id, name})

  @doc "The start `id` has its place, so a count of places made from now on shows it."
  @spec placed(GenServer.server(), String.t()) :: :ok
  def placed(server \\ __MODULE__, id), do: GenServer.cast(server, {:placed, id})

  @doc "The start `id` runs nowhere."
  @spec drop(GenServer.server(), String.t()) :: :ok
  def drop(server \\ __MODULE__, id), do: GenServer.cast(server, {:drop, id})

  @impl GenServer
  def init(opts) do
    now = Keyword.get(opts, :now, fn -> System.system_time(:millisecond) end)
    {:ok, %{now: now, picks: %{}}}
  end

  @impl GenServer
  def handle_call({:choose, id, here, linked, start}, _from, state) do
    now = state.now.()
    picks = state.picks |> Map.delete(id) |> Map.filter(fn {_id, pick} -> recent?(pick, now) end)
    [here | linked] = Enum.map([here | linked], &counted(&1, Map.values(picks)))

    [{first, _why} | _] = answer = Scheduler.choose(here, linked, start)
    record(id, start, [here | linked], answer)
    pick = %{name: first, at: now, placed_at: nil}
    {:reply, answer, %{state | picks: Map.put(picks, id, pick)}}
  end

  @impl GenServer
  def handle_cast({:asks, id, name}, state),
    do: {:noreply, change(state, id, &%{&1 | name: name, at: state.now.(), placed_at: nil})}

  def handle_cast({:placed, id}, state),
    do: {:noreply, change(state, id, &%{&1 | placed_at: state.now.()})}

  def handle_cast({:drop, id}, state),
    do: {:noreply, %{state | picks: Map.delete(state.picks, id)}}

  defp change(%{picks: picks} = state, id, change) when is_map_key(picks, id),
    do: %{state | picks: Map.update!(picks, id, change)}

  defp change(state, _id, _change), do: state

  # A clock set back must not keep a pick for longer.
  defp recent?(%{at: at}, now), do: (now - at) in 0..(@keep_ms - 1)

  defp counted(machine, picks) do
    own = Enum.filter(picks, &(&1.name == machine.name))
    held = Enum.reject(own, &(&1.placed_at && &1.placed_at <= (machine[:read_at] || 0)))
    Map.merge(machine, %{picks: length(own), held: length(held)})
  end

  # The limits in the scheduler are first guesses. These lines are what they get fixed by.
  defp record(id, start, machines, answer) do
    numbers =
      Enum.map_join(machines, "; ", fn machine ->
        known = for {key, value} <- machine.capacity, value != nil, do: {key, value}
        rest = Map.take(machine, [:places, :picks, :held, :cpu_before, :takes?])
        "#{machine.name} #{inspect(Map.new(known) |> Map.merge(rest))}"
      end)

    order = Enum.map_join(answer, ", ", &elem(&1, 0))

    Logger.info(
      "start #{id} (#{start.work}, #{start.how}) asks #{order}: #{answer |> hd() |> elem(1)} #{numbers}"
    )
  end
end
