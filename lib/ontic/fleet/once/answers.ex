defmodule Ontic.Fleet.Once.Answers do
  @moduledoc """
  The answers of `Ontic.Fleet.Once.private/3`, in memory only (ontic.platform.line_requests). Each
  stays for two minutes, since a machine asks again within seconds. All together they hold 32 MB at
  most, and one that has no room is not kept.
  """
  use GenServer

  @kept_ms to_timeout(minute: 2)
  @most 32 * 1024 * 1024

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)

  @doc "Keeps `answer` under `key`, if it can."
  @spec keep(GenServer.server(), term(), term()) :: :ok
  def keep(server \\ __MODULE__, key, answer) do
    GenServer.call(server, {:keep, key, answer, :erlang.external_size(answer)})
  catch
    # The reason holds the answer, so it goes no further.
    :exit, _why -> :ok
  end

  @doc "The answer under `key`, or nil."
  @spec get(GenServer.server(), term()) :: term() | nil
  def get(server \\ __MODULE__, key), do: GenServer.call(server, {:get, key})

  @impl GenServer
  def init(opts),
    do: {:ok, %{answers: %{}, bytes: 0, most: opts[:most] || @most, ms: opts[:ms] || @kept_ms}}

  @impl GenServer
  def handle_call({:keep, _key, _answer, size}, _from, %{bytes: bytes, most: most} = state)
      when bytes + size > most,
      do: {:reply, :ok, state}

  def handle_call({:keep, key, answer, size}, _from, state) do
    Process.send_after(self(), {:drop, key}, state.ms)
    answers = Map.put(state.answers, key, {answer, size})
    {:reply, :ok, %{state | answers: answers, bytes: state.bytes + size}}
  end

  def handle_call({:get, key}, _from, state) do
    answer = with {answer, _size} <- state.answers[key], do: answer
    {:reply, answer, state}
  end

  @impl GenServer
  def handle_info({:drop, key}, state) do
    {{_answer, size}, answers} = Map.pop(state.answers, key, {nil, 0})
    {:noreply, %{state | answers: answers, bytes: state.bytes - size}}
  end

  # What it keeps can be private, so no crash writes it into the log.
  @impl GenServer
  def format_status(status), do: Map.merge(status, %{state: :left_out, message: :left_out})
end
