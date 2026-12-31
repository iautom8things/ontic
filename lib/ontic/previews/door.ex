defmodule Ontic.Previews.Door do
  @moduledoc """
  Where the owner's browser finds the preview of a linked machine's branch
  (ontic.worktrees.linked_preview_open).

  A door listens on a free port of 127.0.0.1 and carries each connection to that machine over the
  link that is there (`Ontic.Previews.Pipe`). Its address is
  `http://preview-<random>.localhost:<port>`, new for each door. The name is the secret: a
  connection whose first request does not carry it as its host is closed, so another website and a
  program that finds the port get nothing. The host name is its own, so the app shares no cookie
  and no origin with this Ontic.

  At most 32 connections go through one door at a time, and the next one waits for a place. The
  door shuts two minutes after its last connection, and at once when the other machine says that
  the preview or the thread is not there any more.
  """
  use GenServer, restart: :temporary

  alias Ontic.Previews.Pipe

  @places 32
  @idle_ms to_timeout(minute: 2)

  @type target :: %{instance: String.t(), slug: String.t()}

  @doc "Opens a door to the preview of the thread `slug` on `instance` and answers its address."
  @spec open(target()) :: {:ok, String.t()} | {:error, String.t()}
  def open(%{instance: _, slug: _} = target) do
    child = {__MODULE__, {target, Ontic.Env.test_callers()}}

    case DynamicSupervisor.start_child(Ontic.Previews.Doors, child) do
      {:ok, pid} -> {:ok, GenServer.call(pid, :url)}
      {:error, _reason} -> {:error, "Ontic found no free port on this machine."}
    end
  end

  def start_link(init), do: GenServer.start_link(__MODULE__, init)

  @impl GenServer
  def init({target, callers}) do
    Process.flag(:trap_exit, true)
    Process.put(:"$callers", callers)

    options = [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true, nodelay: true]

    with {:ok, listener} <- :gen_tcp.listen(0, options ++ Pipe.socket_options()),
         {:ok, port} <- :inet.port(listener) do
      name = Base.encode32(:crypto.strong_rand_bytes(20), case: :lower, padding: false)
      host = "preview-#{name}.localhost:#{port}"
      door = self()
      spawn_link(fn -> accept(listener, door) end)

      {:ok,
       wait(%{
         target: target,
         host: host,
         listener: listener,
         placed: MapSet.new(),
         waiting: :queue.new(),
         timer: nil
       })}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  # Each connection gets a process of its own, which reads nothing before it owns the socket.
  defp accept(listener, door) do
    with {:ok, socket} <- :gen_tcp.accept(listener) do
      pipe = GenServer.call(door, :pipe)
      if :gen_tcp.controlling_process(socket, pipe) == :ok, do: send(pipe, {:socket, socket})
      accept(listener, door)
    end
  end

  @impl GenServer
  def handle_call(:url, _from, state), do: {:reply, "http://" <> state.host, state}

  def handle_call(:pipe, _from, state) do
    door = self()
    callers = Process.get(:"$callers")
    %{target: target, host: host} = state

    pipe =
      spawn_link(fn ->
        Process.put(:"$callers", callers)
        Pipe.run(target, host, fn -> GenServer.call(door, :place, :infinity) end)
      end)

    {:reply, pipe, state}
  end

  def handle_call(:place, {pid, _tag} = from, state) do
    if MapSet.size(state.placed) < @places,
      do: {:reply, :ok, place(state, pid)},
      else: {:noreply, %{state | waiting: :queue.in(from, state.waiting)}}
  end

  @impl GenServer
  def handle_info({:EXIT, _pid, {:shutdown, :gone} = why}, state), do: {:stop, why, state}

  def handle_info({:EXIT, pid, _why}, state) do
    waiting = :queue.filter(fn {waiter, _tag} -> waiter != pid end, state.waiting)
    state = %{state | waiting: waiting}

    if MapSet.member?(state.placed, pid),
      do: {:noreply, next(%{state | placed: MapSet.delete(state.placed, pid)})},
      else: {:noreply, state}
  end

  # A timer that was cancelled after it fired leaves its message behind. Connections that never
  # asked for a place end with the door.
  def handle_info({:idle, ref}, %{timer: {ref, _timer}} = state),
    do: {:stop, {:shutdown, :idle}, state}

  def handle_info(_message, state), do: {:noreply, state}

  defp next(state) do
    case :queue.out(state.waiting) do
      {{:value, {pid, _tag} = from}, waiting} ->
        GenServer.reply(from, :ok)
        place(%{state | waiting: waiting}, pid)

      {:empty, _none} ->
        if MapSet.size(state.placed) == 0, do: wait(state), else: state
    end
  end

  defp place(state, pid) do
    with {_ref, timer} <- state.timer, do: Process.cancel_timer(timer)
    %{state | placed: MapSet.put(state.placed, pid), timer: nil}
  end

  defp wait(state) do
    ref = make_ref()
    after_ms = Keyword.get(Ontic.Env.get(__MODULE__, []), :idle_ms, @idle_ms)
    %{state | timer: {ref, Process.send_after(self(), {:idle, ref}, after_ms)}}
  end
end
