defmodule Ontic.Swarms.Roster do
  @moduledoc """
  Starts the workers of a swarm as its members (ontic.swarms.members).

  A member is written before its worker starts, and its id is the worker's start id.
  So a start that is cut and comes again answers with the same worker, and the worker
  knows its handle in its first message (`intro/1`), before the start has answered.
  """
  import Ecto.Query

  alias Ontic.{Repo, Swarms, Workers}
  alias Ontic.Agents.Presence
  alias Ontic.Swarms.{Board, Member, Swarm}
  alias Ontic.Workers.{Tickets, Worker}

  @handle ~r/\A[a-z][a-z0-9_-]{0,23}\z/
  @reserved ~w(coordinator owner ontic all everyone)
  @at_once 4

  @doc """
  Checks all of `members` against the swarm's `domain` before anything is written:
  handles, what each works on, and that its work is of that domain.
  """
  @spec check(Workers.caller(), :work | :personal, [map()]) :: :ok | {:error, String.t()}
  def check(caller, domain, members) do
    handles = Enum.map(members, & &1.handle)

    if handles == Enum.uniq(handles) do
      Enum.reduce_while(members, :ok, fn member, :ok ->
        case check_one(caller, domain, member) do
          :ok -> {:cont, :ok}
          {:error, why} -> {:halt, {:error, "@#{member.handle}: #{why}"}}
        end
      end)
    else
      {:error, "Each member needs a handle of its own."}
    end
  end

  defp check_one(caller, domain, member) do
    with :ok <- handle(member.handle),
         {:ok, own} <- domain(caller, member) do
      if own == domain,
        do: :ok,
        else: {:error, "This swarm is #{domain} and that work is #{own}. A swarm has one domain."}
    end
  end

  defp handle(handle) when handle in @reserved, do: {:error, "This name is taken."}

  defp handle(handle) do
    if handle =~ @handle,
      do: :ok,
      else:
        {:error, "A handle has up to 24 small letters, digits, - or _, and begins with a letter."}
  end

  defp domain(caller, %{ticket_ref: ref} = member) when is_binary(ref) do
    if member[:task] do
      {:error, "Give it a ticket_ref or a task, not both."}
    else
      with {:ok, ticket} <- Tickets.resolve(caller.actor, ref, caller.project),
           do: {:ok, Workers.ticket_domain(ticket)}
    end
  end

  defp domain(caller, %{task: task} = member) when is_binary(task) do
    with {:ok, target} <-
           Workers.brief_target(caller, Keyword.new(Map.take(member, [:repo, :project]))),
         do: {:ok, target.domain}
  end

  defp domain(_caller, _member), do: {:error, "It needs a ticket_ref or a task."}

  @doc "Writes `members` into the running swarm and starts their workers. One answer for each."
  @spec add(Workers.caller(), Swarm.t(), [map()]) :: {:ok, [map()]} | {:error, String.t()}
  def add(caller, swarm, members) do
    with {:ok, rows} <- write(swarm.id, members) do
      answers =
        rows
        |> Enum.zip(members)
        |> Task.async_stream(fn {row, member} -> start(caller, row, member) end,
          max_concurrency: @at_once,
          timeout: :infinity
        )
        |> Enum.map(fn {:ok, answer} -> answer end)

      {:ok, answers}
    end
  end

  defp write(swarm_id, members) do
    Swarms.locked(swarm_id, fn swarm ->
      there = Repo.all(from m in Member, where: m.swarm_id == ^swarm_id)
      # One without a worker is a start that was cut, so it goes on.
      cut = Map.new(for %{target_id: nil} = m <- there, do: {m.handle, m})
      taken = for %{target_id: id, handle: handle} when is_binary(id) <- there, do: handle

      cond do
        swarm.status != :running ->
          {:error, "This swarm is #{swarm.status}. A new goal starts a new one."}

        again = Enum.find(members, &(&1.handle in taken)) ->
          {:error, "@#{again.handle} is in the swarm already, so nobody was added."}

        true ->
          Board.watch!(swarm_id)
          Swarms.changed(swarm_id)
          {:ok, Enum.map(members, &(cut[&1.handle] || row!(swarm_id, &1)))}
      end
    end)
  end

  defp row!(swarm_id, member) do
    Repo.insert!(%Member{
      swarm_id: swarm_id,
      handle: member.handle,
      role: member[:role] || :author,
      target_type: :worker
    })
  end

  defp start(caller, row, member) do
    with :ok <- free(row, member),
         {:ok, answer} <- start_worker(caller, row, member),
         :ok <- seat(row, answer.ticket) do
      %{
        handle: row.handle,
        ref: answer.ticket,
        session_id: answer[:session_id],
        status: answer[:status] || answer[:state]
      }
    else
      {:error, why} ->
        Repo.delete!(row, allow_stale: true)
        Swarms.changed(row.swarm_id)
        %{handle: row.handle, error: why}
    end
  end

  # A worker that runs already never read that it is in a swarm.
  defp free(row, %{ticket_ref: ref}) when is_binary(ref) do
    case Workers.get(ref) do
      %Worker{status: status, start_ids: ids} when status in [:queued, :starting] ->
        if row.id in ids, do: :ok, else: busy(ref)

      %Worker{start_ids: ids} ->
        if row.id in ids or Workers.live_session(ref) == nil, do: :ok, else: busy(ref)

      nil ->
        :ok
    end
  end

  defp free(_row, _brief), do: :ok

  defp busy(ref),
    do: {:error, "#{ref} has a worker already. Write to it, or name another ticket."}

  defp start_worker(caller, row, member) do
    opts =
      member
      |> Map.take([:harness, :model, :profile])
      |> Keyword.new()
      |> Keyword.merge(start_id: row.id, notify: false)

    case member do
      %{ticket_ref: ref} when is_binary(ref) ->
        Workers.start(caller, ref, opts)

      %{task: task} ->
        brief = member |> Map.take([:repo, :project]) |> Keyword.new()
        Workers.start_brief(caller, task, [name: row.handle] ++ brief ++ opts)
    end
  end

  # The start and the worker's first message both know the worker. The first one writes it.
  defp seat(%Member{id: id} = member, ref) do
    Repo.transact(fn ->
      other =
        from m in Member,
          where: m.swarm_id == ^member.swarm_id and m.target_id == ^ref and m.id != ^id

      if Repo.exists?(other) do
        {:error, "#{ref} is another member's worker already."}
      else
        from(m in Member, where: m.id == ^id and is_nil(m.target_id))
        |> Repo.update_all(set: [target_id: ref, updated_at: DateTime.utc_now()])

        Repo.after_commit(fn ->
          Phoenix.PubSub.broadcast(
            Ontic.PubSub,
            Presence.topic(),
            {:thread_changed, {:worker, ref}}
          )
        end)

        Swarms.changed(member.swarm_id)
        {:ok, :seated}
      end
    end)
    |> case do
      {:ok, :seated} -> :ok
      error -> error
    end
  end

  @doc """
  What the first message of a worker says of its swarm, or nil for one that is in none.
  """
  @spec intro(Worker.t()) :: String.t() | nil
  def intro(%Worker{ticket_ref: ref, start_ids: ids}) do
    found =
      Repo.one(
        from m in Member,
          join: s in Swarm,
          on: s.id == m.swarm_id and s.status == :running,
          where: m.target_type == :worker and m.role != :coordinator,
          where: m.target_id == ^ref or m.id in ^ids,
          order_by: [desc: m.inserted_at],
          limit: 1,
          select: {m, s}
      )

    with {member, swarm} <- found do
      _ = seat(member, ref)
      words(member, swarm)
    end
  end

  # copy: agent
  defp words(member, swarm) do
    others =
      Repo.all(
        from m in Member,
          where: m.swarm_id == ^swarm.id and m.id != ^member.id and m.role != :coordinator,
          order_by: [asc: m.inserted_at],
          select: {m.handle, m.role}
      )

    beside =
      Enum.map_join(others, ", ", fn
        {handle, :reviewer} -> "@#{handle} (reviews)"
        {handle, _author} -> "@#{handle}"
      end)

    "You are @#{member.handle} in a swarm: agents that work on one goal and share a board. " <>
      "@coordinator started you and leads it. " <>
      if(others != [], do: "Beside you work #{beside}. ", else: "") <>
      "The goal of the swarm: #{swarm.goal}\n\n" <>
      "Read the board with swarm_read and write on it with swarm_post. A post wakes only the members you name, " <>
      "and one that names nobody wakes @coordinator. So post what others must know, and name somebody only when you need something: no thanks and no status notes. " <>
      "When you need an answer, ask on the board and end your turn. The answer wakes you. " <>
      role(member.role) <> "\n\n"
  end

  defp role(:reviewer), do: "You review: read the others' branches and change no file."

  defp role(_author),
    do:
      "Write only in your own worktree. Two members can change the same file, so say on the board when you change one that others need."
end
