defmodule Ontic.Runtime.Places do
  @moduledoc """
  How many turns of started agents run at once on this machine
  (ontic.runtime.session.req.turns_at_once). It is the brake on agents that
  start agents without end, at any depth.

  A place is held by a running turn, never by a session. An agent that waits
  for the agents it started holds none, and neither does one that waits for the
  owner, so nobody waits in a circle. Counted are the turns of helpers and
  workers, and a chat's turn that another agent's message started. The owner's
  own message always runs at once.

  There are `limit/0` places, at least 48 and six for each worker that may run
  at once, since an agent mostly waits for its model. When all are taken the
  next turn waits in line. An agent woken by a message, such as the answer it waits
  for, goes before an agent that has not begun. Within each group the oldest
  goes first.

  A new helper that finds no place gets its row and its brief but no program
  yet: it waits in line (`line_up/1`) and starts when its place comes. The line
  lives in memory. The messages behind it are in the inbox, so after a restart
  Recovery and the sessions line up again.
  """
  use GenServer

  # A place somebody was given and did not take in time goes to the next.
  @unused to_timeout(second: 10)
  @starting to_timeout(second: 90)
  @every to_timeout(second: 1)

  @type rank :: :woken | :new

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The most turns of started agents at once. `config :ontic, Ontic.Runtime.Places, limit: n` sets it."
  @spec limit() :: pos_integer()
  def limit,
    do: Keyword.get(Ontic.Env.get(__MODULE__, []), :limit) || max(48, 6 * Ontic.Workers.cap())

  @doc "Asks for a place for the next turn of session `id`, the caller. `:wait` keeps it in line."
  @spec ask(String.t(), rank()) :: :go | :wait
  def ask(id, rank), do: call({:ask, id, rank, self()}, :go)

  @doc "Books a place for a session that has no id yet."
  @spec book() :: {:ok, reference()} | :full
  def book do
    ref = make_ref()
    if call({:book, ref}, :go) == :go, do: {:ok, ref}, else: :full
  end

  @doc "Gives a booked place to session `id`."
  @spec assign(reference(), String.t()) :: :ok
  def assign(ref, id), do: call({:assign, ref, id}, :ok)

  @doc "Puts a helper that has no program yet in line. Answers its position."
  @spec line_up(String.t()) :: pos_integer()
  def line_up(id), do: call({:line_up, id, Ontic.Env.test_callers()}, 1)

  @doc "Session `id`, the caller, began a turn, whether it asked or not."
  @spec take(String.t()) :: :ok
  def take(id), do: call({:take, id, self()}, :ok)

  @doc "Gives the place of `id` back, or takes it out of the line."
  @spec give(String.t() | reference()) :: :ok
  def give(id), do: call({:give, id}, :ok)

  # Without this process agents go on uncounted. The brake never stops them.
  defp call(request, without) do
    GenServer.call(__MODULE__, {scope(), limit(), request})
  catch
    :exit, _ -> without
  end

  # Tests that run side by side each count their own.
  defp scope, do: Ontic.Env.test_topic("turns")

  @impl GenServer
  def init(nil), do: {:ok, %{scopes: %{}, timer: nil}}

  @impl GenServer
  def handle_call({scope, limit, request}, _from, state) do
    turns = Map.get(state.scopes, scope, %{held: %{}, line: [], limit: limit})
    {answer, turns} = request(request, %{turns | limit: limit})
    {:reply, answer, state |> put(scope, serve(turns)) |> tick()}
  end

  @impl GenServer
  def handle_info(:tick, state) do
    now = now()

    state =
      Enum.reduce(state.scopes, %{state | timer: nil}, fn {scope, turns}, state ->
        {unused, held} = Map.split_with(turns.held, fn {_, p} -> p.until && p.until <= now end)
        for {_id, place} <- unused, do: forget(place)
        put(state, scope, serve(%{turns | held: held}))
      end)

    {:noreply, tick(state)}
  end

  def handle_info({:DOWN, mon, :process, _pid, _reason}, state) do
    state =
      Enum.reduce(state.scopes, state, fn {scope, turns}, state ->
        held = Map.reject(turns.held, fn {_id, place} -> place.mon == mon end)
        line = Enum.reject(turns.line, &(&1.mon == mon))
        put(state, scope, serve(%{turns | held: held, line: line}))
      end)

    {:noreply, tick(state)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp request({:ask, id, rank, pid}, turns) do
    cond do
      Map.has_key?(turns.held, id) ->
        {:go, hold(turns, id, @unused, pid)}

      free?(turns) and turns.line == [] ->
        {:go, hold(turns, id, @unused, pid)}

      true ->
        {:wait, join(turns, id, rank, pid, nil)}
    end
    |> then(fn {answer, turns} ->
      # It may be the first in line for a place that is free.
      served = serve(turns)

      if answer == :wait and Map.has_key?(served.held, id),
        do: {:go, served},
        else: {answer, served}
    end)
  end

  defp request({:book, ref}, turns) do
    if free?(turns) and turns.line == [],
      do: {:go, hold(turns, ref, @starting, nil)},
      else: {:full, turns}
  end

  defp request({:assign, ref, id}, turns) do
    {place, held} = Map.pop(turns.held, ref)
    held = if place, do: Map.put_new(held, id, place), else: held
    {:ok, %{turns | held: held}}
  end

  defp request({:line_up, id, callers}, turns) do
    turns = join(turns, id, :new, nil, callers)
    {Enum.find_index(turns.line, &(&1.id == id)) + 1, turns}
  end

  defp request({:take, id, pid}, turns),
    do: {:ok, hold(%{turns | line: leave(turns.line, id)}, id, nil, pid)}

  defp request({:give, id}, turns) do
    {place, held} = Map.pop(turns.held, id)
    forget(place)
    {:ok, %{turns | held: held, line: leave(turns.line, id)}}
  end

  defp free?(turns), do: map_size(turns.held) < turns.limit

  defp hold(turns, id, unused, pid) do
    old = turns.held[id]
    mon = (old && old.mon) || (pid && Process.monitor(pid))
    until = if unused, do: now() + unused
    until = if old && old.until == nil, do: nil, else: until
    %{turns | held: Map.put(turns.held, id, %{mon: mon, until: until})}
  end

  # Woken agents first, then by age. Who asks again keeps its place in line.
  defp join(turns, id, rank, pid, callers) do
    if Enum.any?(turns.line, &(&1.id == id)) do
      turns
    else
      entry = %{
        id: id,
        order: {if(rank == :woken, do: 0, else: 1), System.unique_integer([:monotonic])},
        mon: pid && Process.monitor(pid),
        callers: callers
      }

      %{turns | line: Enum.sort_by([entry | turns.line], & &1.order)}
    end
  end

  defp leave(line, id) do
    {gone, line} = Enum.split_with(line, &(&1.id == id))
    Enum.each(gone, &forget/1)
    line
  end

  # A running session finds its place when it asks again, within a second. One
  # that has no program yet is started.
  defp serve(%{line: [next | line]} = turns) do
    if free?(turns) do
      if is_nil(next.mon), do: launch(next)

      place = %{
        mon: next.mon,
        until: now() + if(next.mon, do: @unused, else: @starting)
      }

      serve(%{turns | line: line, held: Map.put(turns.held, next.id, place)})
    else
      turns
    end
  end

  defp serve(turns), do: turns

  defp launch(%{id: id, callers: callers}) do
    Task.Supervisor.start_child(Ontic.Ops.Health.Tasks, fn ->
      Ontic.Env.adopt_callers(callers)
      Ontic.Helpers.start_waiting(id)
    end)
  end

  defp forget(%{mon: mon}) when is_reference(mon), do: Process.demonitor(mon, [:flush])
  defp forget(_entry), do: :ok

  defp put(state, scope, %{held: held, line: []}) when held == %{},
    do: %{state | scopes: Map.delete(state.scopes, scope)}

  defp put(state, scope, turns), do: %{state | scopes: Map.put(state.scopes, scope, turns)}

  # Only an unused place needs the clock.
  defp tick(%{timer: nil} = state) do
    if Enum.any?(state.scopes, fn {_, t} -> Enum.any?(t.held, fn {_, p} -> p.until end) end),
      do: %{state | timer: Process.send_after(self(), :tick, @every)},
      else: state
  end

  defp tick(state), do: state

  defp now, do: System.monotonic_time(:millisecond)
end
