defmodule Ontic.SharedBoards do
  @moduledoc """
  Boards that share one remote, in memory, for `Ontic.Bw`. Each board is a machine's clone. A sync is
  atomic, as a push is: it brings what the remote has and gives what it lacks. Comments of both
  sides stay, as bw replays them.

  With `race/3` two machines run at the same time, and a seed decides who does the next command.
  """
  @behaviour Ontic.Bw

  @doc "Starts the remote. Each of `boards` is an empty clone of it."
  def start!(boards) do
    clones = Map.new(boards, &{&1, %{}})
    state = %{remote: %{}, clones: clones, n: 0, down: [], race: nil, next: nil}
    pid = ExUnit.Callbacks.start_supervised!({Agent, fn -> state end})

    Ontic.TestEnv.put(Ontic.Bw,
      impl: __MODULE__,
      remote: pid,
      boards: for(b <- boards, do: {b, :work})
    )

    pid
  end

  @doc "The remote of `board` does not answer, or with `:none` it has none."
  def down(pid, board, how \\ :down),
    do: Agent.update(pid, &%{&1 | down: [{board, how} | &1.down]})

  @doc """
  What happens at the next `word`, once: a function runs just before it, or with `:lose` the
  command runs and its caller hears an error.
  """
  def next(pid, word, what), do: Agent.update(pid, &%{&1 | next: {word, what}})

  def up(pid), do: Agent.update(pid, &%{&1 | down: []})

  @doc "Empties the remote and every clone, and answers `pid`."
  def clear(pid) do
    empty = &Map.new(&1, fn {board, _tickets} -> {board, %{}} end)
    Agent.update(pid, &%{&1 | remote: %{}, clones: empty.(&1.clones)})
    pid
  end

  @doc "The tickets of the remote."
  def tickets(pid), do: Agent.get(pid, &Map.values(&1.remote))

  @doc "Runs `funs`, one for each board, command by command in an order that `seed` gives."
  def race(pid, funs, seed) do
    test = self()

    tasks =
      for {board, fun} <- funs do
        Task.async(fn ->
          answer = fun.()
          send(test, {:over, board})
          answer
        end)
      end

    Agent.update(pid, &%{&1 | race: test})
    turns(Map.keys(Map.new(funs)), %{}, :rand.seed_s(:exsss, seed))
    Agent.update(pid, &%{&1 | race: nil})
    Task.await_many(tasks)
  end

  defp turns([], _waiting, _seed), do: :ok

  defp turns(running, waiting, seed) when map_size(waiting) == length(running) do
    {n, seed} = :rand.uniform_s(length(running), seed)
    board = Enum.at(running, n - 1)
    {from, waiting} = Map.pop!(waiting, board)
    send(from, :go)
    turns(running, waiting, seed)
  end

  defp turns(running, waiting, seed) do
    receive do
      {:over, board} -> turns(running -- [board], waiting, seed)
      {:turn, board, from} -> turns(running, Map.put(waiting, board, from), seed)
    after
      5_000 -> raise "a machine neither ended nor ran a command"
    end
  end

  @impl true
  def url(_board, _id), do: :bare

  @impl true
  def run(["-C", board | args]) do
    pid = Keyword.fetch!(Ontic.Env.get(Ontic.Bw), :remote)

    if test = Agent.get(pid, & &1.race) do
      send(test, {:turn, board, self()})
      receive do: (:go -> :ok)
    end

    case Agent.get_and_update(pid, &due(hd(args), &1)) do
      nil ->
        Agent.get_and_update(pid, &command(args, board, &1))

      :lose ->
        Agent.get_and_update(pid, &command(args, board, &1))
        {:error, "timeout"}

      before ->
        before.()
        Agent.get_and_update(pid, &command(args, board, &1))
    end
  end

  defp due(word, %{next: {word, what}} = state), do: {what, %{state | next: nil}}
  defp due(_word, state), do: {nil, state}

  defp command(["sync"], board, state) do
    case List.keyfind(state.down, board, 0) do
      {_board, :none} ->
        {{:ok, "no remote configured\n"}, state}

      {_board, :down} ->
        {{:error, "could not read from remote repository"}, state}

      nil ->
        both = Map.merge(state.remote, state.clones[board], fn _id, a, b -> merge(a, b) end)
        {{:ok, "pushed\n"}, %{state | remote: both, clones: Map.put(state.clones, board, both)}}
    end
  end

  defp command(["list", "--json" | flags], board, state) do
    text = flag(flags, "--grep") || ""
    parent = flag(flags, "--parent")

    found =
      for {_id, t} <- state.clones[board],
          t["description"] =~ text and (parent == nil or t["parent"] == parent),
          do: t

    {json(Enum.map(found, &Map.delete(&1, "comments"))), state}
  end

  defp command(["show", id, "--json"], board, state) do
    case state.clones[board][id] do
      nil -> {{:error, "bw show failed (exit 1): error: no issue found matching #{id}"}, state}
      ticket -> {json(ticket), state}
    end
  end

  defp command(["history", id, "--json" | _flags], board, state),
    do: {json(state.clones[board][id]["history"] || []), state}

  defp command(["create", title, "--json" | flags], board, state) do
    text = flag(flags, "--description") || ""
    id = "chk-#{state.n}"
    ticket = %{"id" => id, "title" => title, "description" => text, "status" => "open"}
    ticket = Map.put(ticket, "parent", flag(flags, "--parent"))
    now = DateTime.to_iso8601(DateTime.utc_now())
    put(state, board, Map.merge(ticket, %{"created" => now, "comments" => []}))
  end

  defp command(["comment", id, text | _flags], board, state) do
    comment = %{"text" => text, "n" => state.n}
    put(state, board, Map.update!(state.clones[board][id], "comments", &(&1 ++ [comment])))
  end

  defp command(["update", id, "--json" | flags], board, state) do
    text = flag(flags, "--description")
    put(state, board, Map.put(state.clones[board][id], "description", text))
  end

  defp command([word, id, "--json" | _flags], board, state) when word in ["close", "reopen"] do
    status = if word == "close", do: "closed", else: "open"
    at = Calendar.strftime(DateTime.utc_now(), "%Y-%m-%d %H:%M")
    ticket = state.clones[board][id]
    line = %{"intent" => "#{word} #{id}", "timestamp" => at}
    history = [line | ticket["history"] || []]
    put(state, board, Map.merge(ticket, %{"status" => status, "history" => history}))
  end

  defp flag(flags, name) do
    with [_name, value] <- flags |> Enum.drop_while(&(&1 != name)) |> Enum.take(2),
         do: value,
         else: (_none -> nil)
  end

  defp put(state, board, ticket) do
    ticket = Map.put(ticket, "at", state.n)
    state = put_in(state.clones[board][ticket["id"]], ticket)
    {json(ticket), %{state | n: state.n + 1}}
  end

  defp merge(a, b) do
    comments = Enum.uniq(a["comments"] ++ b["comments"]) |> Enum.sort_by(& &1["n"])
    Map.put(if(a["at"] > b["at"], do: a, else: b), "comments", comments)
  end

  defp json(value), do: {:ok, Jason.encode!(value)}
end
