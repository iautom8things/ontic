defmodule Ontic.Bw.BoardServer do
  @moduledoc "Serializes writes and shares concurrent sync results for one board."

  use GenServer, restart: :temporary

  alias Ontic.Bw.{BoardRegistry, BoardSupervisor, BoardTasks, Boards, Store}

  @retryable [
    "ref disappeared",
    "ref moved",
    "object not found",
    "packfile not found",
    "commit failed: build tree: rename"
  ]

  def run(board, kind, operation) when kind in [:write, :sync] do
    timeout = if kind == :sync, do: to_timeout(second: 90), else: to_timeout(second: 70)
    callers = Ontic.Env.test_callers()

    with {:ok, server} <- server(board) do
      GenServer.call(server, {kind, operation, callers}, timeout)
    end
  end

  @doc false
  def retry(operation) do
    case operation.() do
      {:error, message} = error when is_binary(message) ->
        if String.contains?(message, @retryable) do
          Process.sleep(Enum.random(150..300))
          operation.()
        else
          error
        end

      result ->
        result
    end
  end

  def start_link(board), do: GenServer.start_link(__MODULE__, board, name: name(board))

  defp name(board), do: {:via, Registry, {BoardRegistry, board}}

  defp server(board) do
    case GenServer.whereis(name(board)) do
      nil ->
        case DynamicSupervisor.start_child(BoardSupervisor, {__MODULE__, board}) do
          {:error, {:already_started, pid}} -> {:ok, pid}
          result -> result
        end

      pid ->
        {:ok, pid}
    end
  end

  @impl GenServer
  def init(board), do: {:ok, %{board: board, running: nil, queue: :queue.new()}}

  @impl GenServer
  def handle_call({:sync, operation}, from, state),
    do: handle_call({:sync, operation, []}, from, state)

  def handle_call({:write, operation}, from, state),
    do: handle_call({:write, operation, []}, from, state)

  def handle_call({:sync, _operation, _callers}, from, %{running: {:sync, task, waiters}} = state) do
    {:noreply, %{state | running: {:sync, task, [from | waiters]}}}
  end

  def handle_call({kind, operation, callers}, from, state) do
    queue = enqueue(state.queue, kind, operation, callers, from)
    {:noreply, start_next(%{state | queue: queue})}
  end

  @impl GenServer
  def handle_info(
        {ref, {result, before, after_write}},
        %{running: {kind, %{ref: ref}, waiters}} = state
      ) do
    Process.demonitor(ref, [:flush])
    finish(kind, state.board, result, before, after_write)
    Enum.each(waiters, &GenServer.reply(&1, result))
    {:noreply, start_next(%{state | running: nil})}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{running: {kind, %{ref: ref}, waiters}} = state
      ) do
    finish(kind, state.board, :stopped, :unknown, :stopped)
    Enum.each(waiters, &GenServer.reply(&1, {:error, "The board command stopped. Try again."}))
    {:noreply, start_next(%{state | running: nil})}
  end

  defp enqueue(queue, :sync, operation, callers, from) do
    case :queue.out_r(queue) do
      {{:value, {:sync, pending, pending_callers, waiters}}, rest} ->
        :queue.in({:sync, pending, pending_callers, [from | waiters]}, rest)

      _ ->
        :queue.in({:sync, operation, callers, [from]}, queue)
    end
  end

  defp enqueue(queue, :write, operation, callers, from),
    do: :queue.in({:write, operation, callers, [from]}, queue)

  defp start_next(%{running: nil, queue: queue} = state) do
    case :queue.out(queue) do
      {{:value, {kind, operation, callers, waiters}}, rest} ->
        if kind == :sync, do: Store.set_syncing(state.board, true)

        task =
          Task.Supervisor.async_nolink(BoardTasks, fn ->
            Ontic.Env.adopt_callers(callers)
            run_operation(kind, state.board, operation)
          end)

        %{state | running: {kind, task, waiters}, queue: rest}

      {:empty, _queue} ->
        state
    end
  end

  defp start_next(state), do: state

  defp run_operation(:sync, _board, operation), do: {operation.(), nil, nil}

  defp run_operation(:write, board, operation) do
    before = Boards.head_sha(board)
    result = operation.()
    {result, before, Boards.head_sha(board)}
  end

  defp finish(:sync, board, _result, _before, _after_write), do: Store.set_syncing(board, false)

  defp finish(:write, board, result, before, after_write),
    do: Store.apply_write(board, before, after_write, changed_tickets(result), [])

  defp changed_tickets({:ok, %{"id" => _} = ticket}), do: [ticket]
  defp changed_tickets({:ok, {first, second}}), do: [first, second]
  defp changed_tickets({:error, {:partial_create, ticket, _}}), do: [ticket]

  defp changed_tickets({:ok, result}) when is_map(result) do
    (result["closed"] || List.wrap(result["issue"])) ++
      Enum.filter(result["unblocked"] || [], &match?(%{"id" => _}, &1))
  end

  defp changed_tickets(_result), do: []
end
