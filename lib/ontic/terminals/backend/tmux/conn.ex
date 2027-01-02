defmodule Ontic.Terminals.Backend.Tmux.Conn do
  @moduledoc """
  Follows one terminal for its sink: a control client of tmux on two pipes. It ends with its
  sink, and the client with it. The terminal stays.

  The program runs in a pane that stays when it ends, so its exit code and its last words can
  still be read. tmux does not say reliably that it ended, and version 3.4 drops what it wrote
  last. So this process looks twice a second, and then gives the sink the whole screen once
  more before `:terminal_exit`.
  """
  use GenServer, restart: :temporary

  alias Ontic.Terminals.Backend.Tmux
  alias Ontic.Terminals.Backend.Tmux.{Screen, Server, Stream}
  alias Ontic.Terminals.CrashReport

  @look_ms 500
  # So many bytes of input in one command.
  @piece 1_000
  @last_bytes 256 * 1024

  @keys %{
    ctrl_c: "C-c",
    ctrl_d: "C-d",
    ctrl_z: "C-z",
    enter: "Enter",
    esc: "Escape",
    tab: "Tab",
    up: "Up",
    down: "Down",
    left: "Left",
    right: "Right",
    space: "Space",
    y: "y",
    n: "n"
  }

  @spec open(String.t(), String.t(), pid()) ::
          {:ok, pid()} | {:error, :already_open | :unavailable}
  def open(session, pane, sink) do
    name = {:global, {__MODULE__, Server.name(), session}}

    with {:error, {:already_started, pid}} <-
           GenServer.start(__MODULE__, {session, pane, sink}, name: name),
         false <- call(pid, :followed?) do
      open(session, pane, sink)
    else
      {:ok, pid} -> {:ok, pid}
      true -> {:error, :already_open}
      # It ended in between.
      {:error, :gone} -> open(session, pane, sink)
      {:error, :unavailable} = error -> error
    end
  end

  @spec call(pid(), term()) :: term()
  def call(conn, message) do
    GenServer.call(conn, message)
  catch
    :exit, {:timeout, _} -> {:error, :unavailable}
    :exit, _ended -> {:error, :gone}
  end

  @impl true
  def init({session, pane, sink}) do
    Process.monitor(sink)
    {program, args} = Server.command(["-N", "-C", "attach-session", "-t", "=" <> session])

    port =
      Port.open({:spawn_executable, program}, [
        :binary,
        :exit_status,
        :use_stdio,
        :stderr_to_stdout,
        args: args
      ])

    state = %{
      session: session,
      pane: pane,
      sink: sink,
      port: port,
      stream: Stream.new(pane),
      # The commands that wait for their answers, oldest first: what for, how many answers are
      # still to come, and those that came. The attach itself is the first.
      asked: :queue.from_list([{:attach, 1, []}]),
      ended: nil,
      # The size that was asked for last, and whether one before it pushed rows off the screen.
      size: nil,
      pushed?: false
    }

    {:ok, ask(state, :look, [look(pane)])}
  end

  @impl true
  def handle_call(:followed?, _from, state) do
    if Process.alive?(state.sink) do
      {:reply, true, state}
    else
      :global.unregister_name({__MODULE__, Server.name(), state.session})
      {:stop, :normal, false, state}
    end
  end

  def handle_call({:seed, max_bytes}, _from, state),
    do: {:reply, :ok, ask(state, {:seed, max_bytes}, Screen.commands(state.pane))}

  def handle_call({:input, input}, _from, state),
    do: {:reply, :ok, Enum.reduce(input_commands(input, state.pane), state, &ask(&2, :input, &1))}

  def handle_call({:resize, cols, rows}, _from, state) do
    size = {cols, rows}
    commands = [above(state.pane), resize_to(state.pane, size), above(state.pane)]
    {:reply, :ok, ask(%{state | size: size}, {:resize, size}, commands)}
  end

  @impl true
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    {events, stream} = Stream.feed(state.stream, data)
    handle(events, %{state | stream: stream})
  end

  def handle_info({port, {:exit_status, _code}}, %{port: port} = state), do: lost(state, "")
  def handle_info(:look, state), do: {:noreply, ask(state, :look, [look(state.pane)])}
  def handle_info({:DOWN, _monitor, :process, _sink, _why}, state), do: {:stop, :normal, state}

  # What they type can be a password, and agents read the log.
  @impl true
  def format_status(status), do: CrashReport.format(status, [:session, :pane])

  ## Events

  defp handle([], state), do: {:noreply, state}

  defp handle([{:output, bytes} | events], state) do
    send(state.sink, {:terminal_bytes, bytes})
    handle(events, state)
  end

  defp handle([{:size, cols, rows} | events], state) do
    send(state.sink, {:terminal_size, cols, rows, :ontic})
    handle(events, state)
  end

  defp handle([{:exit, reason} | _], state), do: lost(state, reason)

  defp handle([{:reply, result, lines} | events], state) do
    {{what, left, answers}, asked} = next(state.asked)
    answers = [lines | answers]

    cond do
      # tmux leaves out the rest of a line of commands after one that failed.
      result == :error ->
        answered(what, {:error, Enum.join(lines, "\n")}, events, %{state | asked: asked})

      left == 1 ->
        answered(what, {:ok, Enum.reverse(answers)}, events, %{state | asked: asked})

      true ->
        handle(events, %{state | asked: :queue.in_r({what, left - 1, answers}, asked)})
    end
  end

  # A program can write lines on its screen that look like an answer inside the real one. That
  # confuses its own terminal at most, and must not end this process.
  defp next(asked) do
    case :queue.out(asked) do
      {{:value, next}, asked} -> {next, asked}
      {:empty, asked} -> {{:nothing, 1, []}, asked}
    end
  end

  defp answered({:seed, max_bytes}, {:ok, answers}, events, state) do
    send(state.sink, {:terminal_seed, Screen.seed(answers, max_bytes)})
    handle(events, state)
  end

  defp answered({:seed, _max_bytes}, {:error, why}, events, state) do
    send(state.sink, {:terminal_seed, {:error, Server.reason(why)}})
    handle(events, state)
  end

  # Lines that fold in a narrower screen need rows, and tmux takes them from the top although those
  # below are empty. Where nothing stood above the screen before, a taller screen for a moment
  # brings them back: it takes rows from above, and gives up empty ones first. tmux gives back only
  # those that folded at the top, so a long prompt further down can leave some above.
  defp answered({:resize, size}, {:ok, [[before], _resized, [now]]}, events, state) do
    pushed? = state.pushed? or (before == "0|0" and now != "0|0")

    case {pushed?, String.split(now, "|")} do
      {true, [rows, "0"]} when rows != "0" and size == state.size ->
        {cols, high} = size
        taller = resize_to(state.pane, {cols, high + String.to_integer(rows)})

        state =
          %{state | pushed?: false}
          |> ask(:refill, [taller, resize_to(state.pane, size), above(state.pane)])

        handle(events, state)

      # Another size is on its way, and its answer does it.
      {true, [rows, "0"]} when rows != "0" ->
        handle(events, %{state | pushed?: true})

      _nothing_went ->
        handle(events, %{state | pushed?: false})
    end
  end

  # All who watch begin again once the whole screen is back. Else their own one shows more.
  defp answered(:refill, {:ok, [_taller, _size, ["0|0"]]}, events, state),
    do: handle(events, ask(state, {:seed, @last_bytes}, Screen.commands(state.pane)))

  defp answered(:last, answer, _events, state) do
    with {:ok, answers} <- answer, {:ok, %{vt: vt}} <- Screen.seed(answers, @last_bytes) do
      # Resets the terminal first, which also empties its scrollback.
      send(state.sink, {:terminal_bytes, "\ec" <> vt})
    end

    Server.run(["kill-session", "-t", "=" <> state.session])
    send(state.sink, {:terminal_exit, state.ended})
    {:stop, :normal, state}
  end

  defp answered(:look, {:ok, [[line]]}, events, state) do
    case String.split(line, "|") do
      ["1", status, signal] -> handle(events, ended(state, Tmux.exit_code(status, signal)))
      _runs -> handle(events, look_later(state))
    end
  end

  defp answered(:look, _error, events, state), do: handle(events, look_later(state))
  defp answered(_what, _answer, events, state), do: handle(events, state)

  # Versions 3.3 and 3.4 can miss how a program ended, until another one they started ends.
  defp ended(%{ended: nil} = state, nil),
    do: %{state | ended: :unknown} |> ask(:reap, ["run-shell -b true"]) |> look_later()

  defp ended(state, code), do: ask(%{state | ended: code}, :last, Screen.commands(state.pane))

  defp look_later(state) do
    Process.send_after(self(), :look, @look_ms)
    state
  end

  # Somebody closed the terminal, or the client or the server ended under it.
  defp lost(state, reason) do
    message =
      with "" <- reason,
           {:error, :gone} <- Server.run(["has-session", "-t", "=" <> state.session]),
           do: {:terminal_exit, nil},
           else: (_ -> {:terminal_gone, if(reason == "", do: "detached", else: reason)})

    send(state.sink, message)
    {:stop, :normal, state}
  end

  ## Commands

  defp resize_to(pane, {cols, rows}), do: "resize-window -t #{pane} -x #{cols} -y #{rows}"

  # How many rows stand above the screen, and whether a full-screen program has the other one.
  defp above(pane), do: ~s(display-message -p -t #{pane} '\#{history_size}|\#{alternate_on}')

  defp look(pane),
    do:
      ~s(display-message -p -t #{pane} '\#{pane_dead}|\#{pane_dead_status}|\#{pane_dead_signal}')

  defp ask(state, what, commands) do
    Port.command(state.port, [Enum.intersperse(commands, " ; "), "\n"])
    %{state | asked: :queue.in({what, length(commands), []}, state.asked)}
  end

  @doc false
  def input_commands({:bytes, bytes}, pane) do
    for piece <- pieces(bytes), do: ["send-keys -t #{pane} -H" <> hex(piece)]
  end

  def input_commands({:paste, text}, pane) do
    # An escape character could end the paste early, and the rest would run as typed.
    text =
      text
      |> String.replace("\r\n", "\n")
      |> String.replace(~r/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/, "")

    if text == "",
      do: [],
      else: [
        ["set-buffer -b ontic \"#{quoted(text)}\"", "paste-buffer -d -p -b ontic -t #{pane}"]
      ]
  end

  def input_commands({:keys, keys}, pane),
    do: [["send-keys -t #{pane} " <> Enum.map_join(keys, " ", &Map.fetch!(@keys, &1))]]

  defp pieces(<<piece::binary-size(@piece), rest::binary>>) when rest != "",
    do: [piece | pieces(rest)]

  defp pieces(""), do: []
  defp pieces(piece), do: [piece]

  defp hex(bytes),
    do: for(<<byte <- bytes>>, into: "", do: " " <> :binary.encode_hex(<<byte>>))

  defp quoted(text) do
    for <<byte <- text>>, into: "" do
      if byte in ?a..?z or byte in ?A..?Z or byte in ?0..?9 or byte == ?\s,
        do: <<byte>>,
        else: "\\" <> (byte |> Integer.to_string(8) |> String.pad_leading(3, "0"))
    end
  end
end
