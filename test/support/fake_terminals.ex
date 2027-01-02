defmodule Ontic.FakeTerminals do
  @moduledoc """
  An `Ontic.Terminals.Backend` that runs no program. A test plays the program: `print/2` writes to
  the screen, `put_facts/2` changes what the backend knows, `exit_program/2` ends it and
  `lose/2` takes the backend away. `inputs/1` lists what was typed.

  It is as strict as the contract: a second `open/2` is refused while the first sink lives. A
  terminal ends with the test that made it.
  """
  @behaviour Ontic.Terminals.Backend

  use GenServer

  @facts %{
    alive?: true,
    cwd: :unknown,
    foreground: "sh",
    idle_shell?: true,
    canonical?: false,
    echo?: false,
    exit_code: nil,
    size: {80, 24},
    size_owner: nil
  }

  ## What a test does

  def print(ref, bytes), do: call(ref, {:print, bytes})
  @doc "`native:` is what `open_native/1` answers."
  def put_facts(ref, facts), do: call(ref, {:put_facts, Map.new(facts)})
  def inputs(ref), do: call(ref, :inputs)
  @doc "What `create/1` got."
  def spec(ref), do: call(ref, :spec)
  def exit_program(ref, code \\ 0), do: call(ref, {:stop, {:terminal_exit, code}})
  def lose(ref, reason \\ :lost), do: call(ref, {:stop, {:terminal_gone, reason}})

  @doc "Gives the size to a native client, or with nil back to who asks."
  def own(ref, size), do: call(ref, {:own, size})

  @doc "Ends the terminal with no message to the sink."
  def vanish(ref), do: call(ref, :vanish)

  ## The backend

  @impl true
  def available?, do: true

  @impl true
  def capabilities,
    do:
      MapSet.new([
        :persistent,
        :native_attach,
        :vt_snapshot,
        :input_mode,
        :process,
        :resize_owner
      ])

  @impl true
  def create(%{idempotency_key: key} = spec) do
    test = List.last([self() | Process.get(:"$callers", [])])

    case GenServer.start(__MODULE__, {spec, test}, name: name(key)) do
      {:ok, _pid} -> {:ok, %{"key" => key}}
      {:error, {:already_started, _pid}} -> {:ok, %{"key" => key}}
    end
  end

  @impl true
  def open(ref, sink) do
    with :ok <- call(ref, {:open, sink}), do: {:ok, ref}
  end

  @impl true
  def seed(conn, max_bytes), do: call(conn, {:seed, max_bytes})

  @impl true
  def input(conn, input), do: call(conn, {:input, input})

  @impl true
  def resize(conn, size, mode), do: call(conn, {:resize, size, mode})

  @impl true
  def read_text(ref, lines: lines), do: call(ref, {:read_text, lines})

  @impl true
  def facts(ref), do: call(ref, :facts)

  @impl true
  def open_native(ref), do: with({:ok, facts} <- facts(ref), do: Map.get(facts, :native, :ok))

  @impl true
  def close(ref) do
    with {:error, :gone} <- call(ref, {:stop, {:terminal_exit, nil}}), do: :ok
  end

  defp name(key), do: {:global, {__MODULE__, key}}

  defp call(%{"key" => key}, message) do
    GenServer.call(name(key), message)
  catch
    :exit, _ -> {:error, :gone}
  end

  ## The terminal

  @impl GenServer
  def init({spec, test}) do
    Process.monitor(test)
    facts = %{@facts | cwd: spec.cwd, size: spec.size}
    {:ok, %{spec: spec, screen: "", facts: facts, inputs: [], sink: nil}}
  end

  @impl GenServer
  def handle_call({:print, bytes}, _from, state) do
    tell(state, {:terminal_bytes, bytes})
    {:reply, :ok, %{state | screen: state.screen <> bytes}}
  end

  def handle_call({:put_facts, facts}, _from, state),
    do: {:reply, :ok, %{state | facts: Map.merge(state.facts, facts)}}

  def handle_call(:inputs, _from, state), do: {:reply, Enum.reverse(state.inputs), state}

  def handle_call(:spec, _from, state), do: {:reply, state.spec, state}

  def handle_call({:stop, message}, _from, state) do
    tell(state, message)
    {:stop, :normal, :ok, state}
  end

  def handle_call(:vanish, _from, state), do: {:stop, :normal, :ok, state}

  def handle_call({:open, sink}, _from, state) do
    if state.sink && Process.alive?(state.sink),
      do: {:reply, {:error, :already_open}, state},
      else: {:reply, :ok, %{state | sink: sink}}
  end

  def handle_call({:seed, max_bytes}, _from, %{screen: screen} = state) do
    vt = binary_part(screen, byte_size(screen), -min(byte_size(screen), max_bytes))
    tell(state, {:terminal_seed, {:ok, %{vt: vt, size: state.facts.size}}})
    {:reply, :ok, state}
  end

  def handle_call({:input, input}, _from, state),
    do: {:reply, :ok, %{state | inputs: [input | state.inputs]}}

  def handle_call({:own, nil}, _from, state),
    do: {:reply, :ok, %{state | facts: %{state.facts | size_owner: nil}}}

  def handle_call({:own, {cols, rows} = size}, _from, state) do
    tell(state, {:terminal_size, cols, rows, :other})
    {:reply, :ok, %{state | facts: %{state.facts | size: size, size_owner: :other}}}
  end

  def handle_call({:resize, _size, :request}, _from, %{facts: %{size_owner: :other}} = state),
    do: {:reply, :ok, state}

  def handle_call({:resize, {cols, rows} = size, _mode}, _from, state) do
    tell(state, {:terminal_size, cols, rows, :ontic})
    {:reply, :ok, %{state | facts: %{state.facts | size: size, size_owner: :ontic}}}
  end

  def handle_call({:read_text, lines}, _from, state) do
    text = state.screen |> String.split("\r\n") |> Enum.take(-lines) |> Enum.join("\n")
    {:reply, {:ok, text}, state}
  end

  def handle_call(:facts, _from, state), do: {:reply, {:ok, state.facts}, state}

  @impl GenServer
  def handle_info({:DOWN, _, :process, _test, _}, state), do: {:stop, :normal, state}

  defp tell(%{sink: nil}, _message), do: :ok
  defp tell(%{sink: sink}, message), do: send(sink, message)
end
