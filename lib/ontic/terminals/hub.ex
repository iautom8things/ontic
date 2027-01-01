defmodule Ontic.Terminals.Hub do
  @moduledoc """
  Brings one terminal to everybody who watches it, and their input back. It is the one sink of the
  terminal at its backend. It starts with the first viewer and ends a minute after the last one
  left. The program runs on without it.

  ## What a viewer gets

  A viewer is a process that called `join/2`. It gets `{:terminal, event}`:

    * `{:seed_start, {cols, rows}}`, `{:output, bytes}` and `:seed_end` - the screen as it is, to
      draw on an emptied terminal. Output follows.
    * `{:output, bytes}` - what came after
    * `{:size, cols, rows, owner}`
    * `{:state, map}` - what stands around the screen (`t:state/0`), when it changed
    * `{:closed, :exited | :gone | :slow}` - the last one

  ## Output

  The first output after a pause goes out at once, so a typed letter shows without delay. What
  follows within 8 ms goes out together, or as soon as it is 64 KiB.

  A viewer says with `ack/3` how much it has drawn. One that is 512 KiB behind gets nothing more
  until it has drawn all it got, and then a fresh seed. So a long output costs a slow phone the
  middle of it, and never holds up the program or another viewer. One that has not caught up
  after 10 seconds is let go.
  """
  use GenServer, restart: :temporary

  alias Ontic.Terminals
  alias Ontic.Terminals.{Backend, InputChunker, Policy, QueryFilter}

  @type state :: %{
          access: :private | :read | :type,
          foreground: String.t() | nil,
          hidden_input: boolean(),
          viewers: pos_integer()
        }

  @flush_ms 8
  @flush_bytes 64 * 1024
  @credit 512 * 1024
  @seed_bytes 256 * 1024
  @idle_ms 60_000
  @slow_ms 10_000
  # So long after output or input the program has settled, and its prompt can be looked at.
  @look_ms 250
  @last_word_ms 1_000

  ## For viewers

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])

  @doc "Makes `viewer` a viewer of the terminal `id`. It leaves when it exits."
  @spec join(Ecto.UUID.t(), pid()) :: {:ok, pid()} | {:error, term()}
  def join(id, viewer \\ self()) do
    with {:ok, hub} <- Terminals.Supervisor.hub(id),
         :ok <- GenServer.call(hub, {:join, viewer}, 15_000),
         do: {:ok, hub}
  catch
    # It ended in between, since the program did or nobody watched for a minute.
    :exit, _ -> {:error, :gone}
  end

  @doc "Says that `viewer` has drawn `bytes` more bytes."
  @spec ack(pid(), pos_integer(), pid()) :: :ok
  def ack(hub, bytes, viewer \\ self()), do: GenServer.cast(hub, {:ack, viewer, bytes})

  @doc "Sends what the owner typed or pasted."
  @spec input(pid(), Backend.input()) :: :ok
  def input(hub, input), do: GenServer.cast(hub, {:input, input})

  @doc "Tells the viewers of the terminal `id` when its row changed. Without a Hub nobody watches."
  @spec look_again(Ecto.UUID.t()) :: :ok
  def look_again(id) do
    with pid when is_pid(pid) <- Terminals.Supervisor.whereis(id), do: send(pid, :look)
    :ok
  end

  @doc "Asks for a size (`c:Ontic.Terminals.Backend.resize/3`)."
  @spec resize(pid(), Backend.size(), :request | :take) :: :ok
  def resize(hub, size, mode), do: GenServer.cast(hub, {:resize, size, mode})

  ## The process

  @impl true
  def init(opts) do
    Ontic.Env.adopt_callers(opts[:callers])

    with %{} = terminal <- Terminals.get(opts[:id]) || {:error, :gone},
         {:ok, backend} <- Terminals.backend(terminal),
         {:ok, conn} <- backend.open(terminal.backend_ref, self()) do
      {:ok,
       %{
         id: terminal.id,
         ref: terminal.backend_ref,
         backend: backend,
         conn: conn,
         filter: QueryFilter.new(),
         # Output that waits for the next flush, and whether one is due.
         waiting: [],
         waiting_bytes: 0,
         flush: nil,
         look: nil,
         state: nil,
         # Whether something was typed since the last look.
         typed: false,
         # Whether a seed is on its way.
         asked: false,
         viewers: %{},
         idle: idle()
       }}
    else
      {:error, why} ->
        # The program ended while nobody watched, so nobody heard its code.
        if why == :gone, do: Terminals.closed(opts[:id], nil)
        {:stop, {:shutdown, why}}
    end
  end

  @impl true
  def handle_call({:join, viewer}, _from, state) do
    if state.idle, do: Process.cancel_timer(state.idle)
    state = forget(state, viewer)

    joined = %{monitor: Process.monitor(viewer), owes: 0, at: :waiting}
    {:reply, :ok, ask_seed(put_in(%{state | idle: nil}.viewers[viewer], joined))}
  end

  @impl true
  def handle_cast({:ack, viewer, bytes}, state) do
    case state.viewers do
      %{^viewer => %{at: at, owes: owes} = joined} ->
        owes = max(owes - bytes, 0)
        # It has drawn all it got, so it can begin again.
        behind? = match?({:behind, _since}, at) and owes == 0
        joined = %{joined | owes: owes, at: if(behind?, do: :waiting, else: at)}
        state = put_in(state.viewers[viewer], joined)
        {:noreply, if(behind?, do: ask_seed(state), else: state)}

      _left ->
        {:noreply, state}
    end
  end

  def handle_cast({:input, {:bytes, bytes}}, state) do
    state = typed(state)
    for piece <- InputChunker.chunk(bytes), do: state.backend.input(state.conn, {:bytes, piece})
    {:noreply, look_soon(state)}
  end

  def handle_cast({:input, input}, state) do
    state = typed(state)
    state.backend.input(state.conn, input)
    {:noreply, look_soon(state)}
  end

  def handle_cast({:resize, size, mode}, state) do
    state.backend.resize(state.conn, size, mode)
    {:noreply, state}
  end

  @impl true
  def handle_info({:terminal_bytes, bytes}, state), do: {:noreply, take(state, bytes)}

  def handle_info({:terminal_seed, answer}, %{asked: true} = state),
    do: {:noreply, seed(flush(%{state | asked: false}), answer)}

  # The backend could not tell where the one before belonged, so everybody begins again.
  def handle_info({:terminal_seed, {:ok, _} = answer}, state) do
    again = fn
      {viewer, %{at: :live} = joined} -> {viewer, %{joined | at: :waiting}}
      other -> other
    end

    state = flush(state)
    {:noreply, seed(%{state | viewers: Map.new(state.viewers, again)}, answer)}
  end

  def handle_info({:terminal_seed, {:error, _why}}, state), do: {:noreply, state}

  def handle_info({:terminal_size, cols, rows, owner}, state) do
    state = flush(state)
    tell_all(state, {:size, cols, rows, owner})
    {:noreply, state}
  end

  def handle_info({:terminal_exit, code}, state) do
    Terminals.closed(state.id, code)
    stop(state, :exited)
  end

  # The program may still run, so its row stays open.
  def handle_info({:terminal_gone, _why}, state), do: stop(state, :gone)

  def handle_info(:flush, %{waiting_bytes: 0} = state), do: {:noreply, %{state | flush: nil}}
  def handle_info(:flush, state), do: {:noreply, state |> flush() |> flush_later()}

  def handle_info(:look, state), do: {:noreply, look(%{state | look: nil})}

  def handle_info({:slow, viewer, since}, state) do
    case state.viewers do
      %{^viewer => %{at: {:behind, ^since}}} ->
        tell(viewer, {:closed, :slow})
        {:noreply, leave(state, viewer)}

      _caught_up ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, _monitor, :process, viewer, _why}, state),
    do: {:noreply, leave(state, viewer)}

  def handle_info(:idle, %{viewers: viewers} = state) when map_size(viewers) == 0,
    do: {:stop, :normal, state}

  def handle_info(:idle, state), do: {:noreply, state}

  ## Output

  defp take(state, bytes) do
    {shown, filter} = QueryFilter.filter(state.filter, bytes)
    size = state.waiting_bytes + byte_size(shown)
    state = %{state | filter: filter, waiting: [state.waiting | shown], waiting_bytes: size}

    cond do
      size == 0 -> state
      state.flush == nil -> state |> flush() |> flush_later() |> look_soon()
      size >= @flush_bytes -> state |> flush() |> look_soon()
      true -> look_soon(state)
    end
  end

  defp flush_later(state), do: %{state | flush: Process.send_after(self(), :flush, @flush_ms)}

  defp flush(%{waiting_bytes: 0} = state), do: state

  defp flush(state) do
    bytes = IO.iodata_to_binary(state.waiting)
    viewers = Map.new(state.viewers, fn {pid, joined} -> {pid, send_to(pid, joined, bytes)} end)
    %{state | viewers: viewers, waiting: [], waiting_bytes: 0}
  end

  defp send_to(pid, %{at: :live, owes: owes} = joined, bytes)
       when owes + byte_size(bytes) > @credit do
    since = make_ref()
    Process.send_after(self(), {:slow, pid, since}, @slow_ms)
    # With nothing to draw it would never ask again.
    if owes == 0, do: ack(self(), 0, pid)
    %{joined | at: {:behind, since}}
  end

  defp send_to(pid, %{at: :live} = joined, bytes) do
    tell(pid, {:output, bytes})
    %{joined | owes: joined.owes + byte_size(bytes)}
  end

  defp send_to(_pid, joined, _bytes), do: joined

  ## Seeds

  # One seed serves all who wait when it comes, also those who came after it was asked for.
  defp ask_seed(%{asked: true} = state), do: state

  defp ask_seed(state) do
    case state.backend.seed(state.conn, @seed_bytes) do
      :ok -> %{state | asked: true}
      {:error, _why} = error -> seed(state, error)
    end
  end

  defp seed(state, {:ok, %{vt: vt, size: size}}) do
    {vt, _filter} = QueryFilter.filter(QueryFilter.new(), vt)
    new = waiting(state)

    for viewer <- new do
      tell(viewer, {:seed_start, size})
      if vt != "", do: tell(viewer, {:output, vt})
      tell(viewer, :seed_end)
    end

    # Who waited hears the state also when it is what the others know.
    known = state.state
    live = Map.new(new, &{&1, live(state.viewers[&1], byte_size(vt))})
    state = look(%{state | viewers: Map.merge(state.viewers, live)})
    if state.state == known and known, do: for(viewer <- new, do: tell(viewer, {:state, known}))
    state
  end

  defp seed(state, {:error, _why}) do
    Enum.reduce(waiting(state), state, fn viewer, state ->
      tell(viewer, {:closed, :gone})
      leave(state, viewer)
    end)
  end

  defp live(joined, size), do: %{joined | at: :live, owes: joined.owes + size}

  defp waiting(state), do: for({viewer, %{at: :waiting}} <- state.viewers, do: viewer)

  ## What stands around the screen

  # A terminal where a secret may have been typed is closed to agents for good
  # (ontic.terminals.policy), before the secret reaches the program.
  defp typed(%{state: %{hidden_input: true}} = state), do: taint(state)
  defp typed(state), do: %{state | typed: true}

  defp taint(state) do
    Terminals.taint(state.id)
    %{state | typed: false}
  end

  defp look_soon(%{look: nil} = state),
    do: %{state | look: Process.send_after(self(), :look, @look_ms)}

  defp look_soon(state), do: state

  defp look(%{viewers: viewers} = state) when map_size(viewers) == 0, do: state

  defp look(state) do
    with {:ok, facts} <- state.backend.facts(state.ref),
         %{access: access} <- Terminals.get(state.id) do
      now = %{
        access: access,
        foreground: if(is_binary(facts.foreground), do: facts.foreground),
        hidden_input: Policy.hidden?(facts),
        viewers: map_size(state.viewers)
      }

      # The prompt can have come just before what was typed, with no look between the two.
      state = if now.hidden_input and state.typed, do: taint(state), else: %{state | typed: false}

      if now != state.state, do: tell_all(state, {:state, now})
      %{state | state: now}
    else
      # The end may be on its way with its code. Without one the row closes all the same.
      {:error, :gone} ->
        Process.send_after(self(), {:terminal_exit, nil}, @last_word_ms)
        state

      _unknown ->
        state
    end
  end

  ## Viewers

  defp leave(state, viewer) do
    state = forget(state, viewer)

    cond do
      state.viewers != %{} -> look_soon(state)
      state.idle == nil -> %{state | idle: idle()}
      true -> state
    end
  end

  defp forget(state, viewer) do
    {joined, viewers} = Map.pop(state.viewers, viewer)
    if joined, do: Process.demonitor(joined.monitor, [:flush])
    %{state | viewers: viewers}
  end

  defp idle, do: Process.send_after(self(), :idle, @idle_ms)

  defp stop(state, why) do
    state = flush(state)
    tell_all(state, {:closed, why})
    {:stop, :normal, state}
  end

  defp tell_all(state, event), do: for({viewer, _} <- state.viewers, do: tell(viewer, event))
  defp tell(viewer, event), do: send(viewer, {:terminal, event})
end
