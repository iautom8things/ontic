defmodule Ontic.Terminals.Backend.Rex.Stream do
  @moduledoc """
  Follows one terminal in Rex for its sink, and brings the input there. It is the conn of
  `Ontic.Terminals.Backend.Rex` and ends with the sink.

  The output comes on a socket of its own, and the screen for a seed on the one for requests. So
  nothing says which output the screen has in it. A seed counts when no output came between the
  question and a millisecond after the answer. After five tries the last one goes out as it is, and
  a second one follows by itself once the output pauses.
  """
  use GenServer, restart: :temporary

  alias Ontic.Terminals.Backend.Rex
  alias Ontic.Terminals.Backend.Rex.{Framing, Link, Wire}
  alias Ontic.Terminals.CrashReport

  @wait_ms 5_000
  @tries 5
  @settle_ms 1
  @pause_ms 250
  # So many messages wait at the sink before this stops to read, which slows the program down.
  @full 64
  @full_ms 5

  def start(ref, sink),
    do: GenServer.start(__MODULE__, {ref, sink, Ontic.Env.test_callers()})

  @impl true
  def init({ref, sink, callers}) do
    Ontic.Env.adopt_callers(callers)
    # It has no name, and a crash report has to say which terminal it was.
    Process.set_label({:terminal, ref["block"]})
    Process.monitor(sink)

    with {:ok, socket} <- Rex.socket(),
         {:ok, %{"ticket" => ticket}} <- Link.request("data.connect", ticket(ref)),
         {:ok, wire} <- Wire.connect(socket, "/api/data", "rex.data.terminal.v1"),
         {:ok, wire} <- Wire.send_frame(wire, {:binary, hello(ticket)}),
         {:ok, wire, framing, rest} <- welcome(wire) do
      state = %{
        ref: ref,
        sink: sink,
        wire: wire,
        framing: framing,
        size: {80, 24},
        # Whether output waits unread, since the sink is behind.
        held?: false,
        seed: nil,
        # A seed that may be off goes out again, as large, once the output pauses.
        pause: nil,
        again: nil,
        # Input that waits, and the request that is under way. Rex gets one at a time, since two
        # could change places.
        queue: :queue.new(),
        writing: nil
      }

      {:ok, state, {:continue, rest}}
    else
      {:error, why} -> {:stop, {:shutdown, why}}
    end
  end

  defp ticket(ref),
    do: Map.merge(Rex.block(ref), %{data_ref_id: "terminal", subprotocol: "rex.data.terminal.v1"})

  defp hello(ticket), do: <<0x01, Base.url_decode64!(ticket, padding: false)::binary>>

  defp welcome(wire) do
    socket = Mint.HTTP.get_socket(wire.conn)

    receive do
      message when is_port(elem(message, 1)) and elem(message, 1) == socket ->
        case Wire.stream(wire, message) do
          {:ok, wire, []} ->
            welcome(wire)

          {:ok, wire, [{:binary, first} | rest]} ->
            with {:ok, framing} <- Framing.hello(first), do: {:ok, wire, framing, rest}

          {:closed, _code, [{:binary, first} | _]} ->
            with {:ok, _framing} <- Framing.hello(first), do: {:error, :gone}

          _closed ->
            {:error, :unavailable}
        end
    after
      @wait_ms -> {:error, :unavailable}
    end
  end

  @impl true
  def handle_continue(frames, state), do: take(frames, state)

  @impl true
  def handle_call({:seed, max}, _from, state) do
    {:reply, :ok, ask(unpause(state), max, 1)}
  end

  def handle_call({:resize, {cols, rows}, mode}, _from, state) do
    %{session_id: session, block_id: block} = Rex.block(state.ref)
    own = %{session_id: session, block_ids: [block], mode: mode}

    answer =
      with {:ok, _owners} <- Link.request("session.own_block", own),
           {:ok, _} <- Rex.call(state.ref, "resize", %{columns: cols, rows: rows}),
           do: :ok

    {:reply, answer, state}
  end

  @impl true
  def handle_cast({:input, item}, state), do: {:noreply, write(push(state, item))}

  @impl true
  def handle_info({:DOWN, _, :process, sink, _}, %{sink: sink} = state),
    do: {:stop, :normal, state}

  def handle_info(:paused, state) do
    state = %{state | pause: nil}
    {:noreply, if(state.seed, do: state, else: ask(state, state.again, 1))}
  end

  def handle_info({:settled, answer}, state), do: {:noreply, settled(state, answer)}

  def handle_info(message, state) do
    with :no <- answered(message, state.seed && state.seed.request, &seeded(state, &1)),
         :no <- answered(message, state.writing, fn _ -> write(%{state | writing: nil}) end) do
      read(message, state)
    else
      state -> {:noreply, state}
    end
  end

  # What they type can be a password, and agents read the log.
  @impl true
  def format_status(status), do: CrashReport.format(status, [:ref])

  defp answered(_message, nil, _then), do: :no

  defp answered(message, request, then) do
    case :gen_server.check_response(message, request) do
      {:reply, answer} -> then.(answer)
      {:error, _link_ended} -> then.({:error, :unavailable})
      :no_reply -> :no
    end
  end

  ## Output

  # The socket gives the next message only after this one is read. So a sink that is behind slows
  # down Rex, and not Ontic's memory.
  defp read(message, state) do
    case Process.info(state.sink, :message_queue_len) do
      {_, waiting} when waiting > @full ->
        Process.send_after(self(), message, @full_ms)
        {:noreply, soil(%{state | held?: true})}

      _reading ->
        case Wire.stream(state.wire, message) do
          {:ok, wire, frames} -> take(frames, %{state | wire: wire, held?: false})
          {:closed, code, frames} -> closed(code, take(frames, state))
          :unknown -> {:noreply, state}
        end
    end
  end

  defp take(frames, state) do
    Enum.reduce_while(frames, {:noreply, state}, fn
      {:binary, bytes}, {:noreply, state} ->
        {events, framing} = Framing.push(state.framing, bytes)

        case Enum.reduce(events, %{state | framing: framing}, &event/2) do
          {:ended, state} -> {:halt, {:stop, :normal, state}}
          state -> {:cont, {:noreply, state}}
        end

      _text, acc ->
        {:cont, acc}
    end)
  end

  defp event(_event, {:ended, _} = ended), do: ended

  defp event({:bytes, bytes}, state) do
    tell(state, {:terminal_bytes, bytes})
    state = soil(state)
    if state.pause, do: pause(state), else: state
  end

  defp event({:frame, %{"type" => "resize", "cols" => cols, "rows" => rows} = frame}, state) do
    tell(state, {:terminal_size, cols, rows, Rex.owner(frame["owner"])})
    %{state | size: {cols, rows}}
  end

  defp event({:frame, %{"type" => "child_exited"} = frame}, state) do
    tell(state, {:terminal_exit, frame["exit_code"]})
    {:ended, state}
  end

  defp event({:frame, _unknown}, state), do: state

  defp closed(_code, {:stop, _, _} = ended), do: ended

  # Rex closed the block, as when somebody closed its pane there.
  defp closed(4000, {:noreply, state}) do
    tell(state, {:terminal_exit, nil})
    {:stop, :normal, state}
  end

  defp closed(_code, {:noreply, state}) do
    tell(state, {:terminal_gone, :disconnected})
    {:stop, :normal, state}
  end

  defp tell(state, message), do: send(state.sink, message)

  ## Seeds

  defp ask(state, max, try) do
    seed = %{max: max, try: try, dirty: state.held?, request: Rex.ask_format(state.ref, max)}
    %{state | seed: seed}
  end

  # Output came, or waits, that the answer may have in it or not.
  defp soil(%{seed: nil} = state), do: state
  defp soil(state), do: put_in(state.seed.dirty, true)

  defp seeded(%{seed: %{dirty: false}} = state, {:ok, _first} = answer) do
    Process.send_after(self(), {:settled, answer}, @settle_ms)
    put_in(state.seed.request, nil)
  end

  defp seeded(state, answer), do: settled(state, answer)

  defp settled(%{seed: %{dirty: true, try: try, max: max}} = state, {:ok, _first})
       when try < @tries,
       do: ask(state, max, try + 1)

  # The rest of a long one is read from what Rex keeps of it, so output meanwhile changes nothing.
  defp settled(%{seed: seed} = state, answer) do
    with {:ok, first} <- answer,
         {:ok, vt} <- Rex.rest(state.ref, first, seed.max) do
      tell(state, {:terminal_seed, {:ok, %{vt: vt, size: state.size}}})
      state = %{state | seed: nil}
      if seed.dirty, do: pause(%{state | again: seed.max}), else: state
    else
      {:error, why} ->
        tell(state, {:terminal_seed, {:error, why}})
        %{state | seed: nil}
    end
  end

  defp pause(state) do
    state = unpause(state)
    %{state | pause: Process.send_after(self(), :paused, @pause_ms)}
  end

  defp unpause(%{pause: nil} = state), do: state

  defp unpause(state) do
    Process.cancel_timer(state.pause)
    %{state | pause: nil}
  end

  ## Input

  # What is typed while a request is under way goes out together.
  defp push(state, {:write, bytes}) do
    case :queue.out_r(state.queue) do
      {{:value, {:write, before}}, queue} when byte_size(before) < 65_536 ->
        %{state | queue: :queue.in({:write, before <> bytes}, queue)}

      _ ->
        %{state | queue: :queue.in({:write, bytes}, state.queue)}
    end
  end

  defp push(state, item), do: %{state | queue: :queue.in(item, state.queue)}

  defp write(%{writing: nil} = state) do
    case :queue.out(state.queue) do
      {{:value, item}, queue} -> %{state | queue: queue, writing: Rex.ask_input(state.ref, item)}
      {:empty, _queue} -> state
    end
  end

  defp write(state), do: state
end
