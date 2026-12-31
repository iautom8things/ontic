defmodule Ontic.Threads.Tidy do
  @moduledoc """
  Settle and unsettle as agents call them, one thread or many at once
  (ontic.tools.thread_tidy).

  Every agent reaches what `Ontic.Threads.Lifecycle.scope/1` gives it. A chat with no
  project, such as the chief of staff's or a standalone thread, also reaches every open
  thread and every agent's own chat on this machine that its domain may see. The session's
  own row says whether it is one, never the agent's name.

  Outside the caller's own threads, and in a call that names many, a settle leaves alone
  whatever is pinned, works or waits for the owner, and whatever started a worker that is
  not done. One look for the whole call says so (`look/1`). A turn that starts right after it
  still shows, since a settled row that works or waits stays in the lists. The pin and the
  domain are asked again on the locked row, so a row that moved out of reach meanwhile
  answers as an unknown one and its new name stays untold.
  """

  import Ecto.Query, only: [dynamic: 1, dynamic: 2, from: 2]

  alias Ontic.{Agents, Identity, Repo, ThreadGroups}
  alias Ontic.Agents.{Agent, Presence}
  alias Ontic.Domains.ProfileDomain
  alias Ontic.Holds.Hold
  alias Ontic.Projects.Project
  alias Ontic.Sessions.Session
  alias Ontic.Threads.{Lifecycle, Thread}
  alias Ontic.Tools.Context
  alias Ontic.Workers.Worker

  @missing {:error, "No thread in your project has that id."}

  @type action :: String.t()

  @doc "Settles or unsettles the thread or chat `key` names."
  @spec one(Context.t(), action(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def one(ctx, action, key) do
    with {:ok, target} <- find(ctx, key) do
      look = if not mine?(target, ctx.session), do: look(action)
      with :ok <- free(target, look), do: put(ctx, action, target, look)
    end
  end

  @doc """
  Settles or unsettles each of `keys`. One that is left alone never stops the rest: the
  answer lists what changed, and each one left alone with why.
  """
  @spec many(Context.t(), action(), [String.t()]) :: {:ok, map()}
  def many(ctx, action, keys) do
    look = look(action)

    {done, left} =
      keys
      |> Enum.uniq()
      |> Enum.map(fn key ->
        with {:ok, target} <- find(ctx, key),
             look = if(not own?(target, ctx.session), do: look),
             :ok <- free(target, look),
             {:ok, changed} <- put(ctx, action, target, look) do
          {:ok, line(key, changed.title, look && key(target) in look.unread)}
        else
          {:error, why} -> {:error, %{thread: key, why: why}}
        end
      end)
      |> Enum.split_with(&match?({:ok, _}, &1))

    done_as = if action == "thread.settle", do: :settled, else: :unsettled
    {:ok, %{done_as => Enum.map(done, &elem(&1, 1)), left_alone: Enum.map(left, &elem(&1, 1))}}
  end

  defp line(key, title, true), do: %{thread: key, title: title, note: "had an unread reply"}
  defp line(key, title, _read), do: %{thread: key, title: title}

  ## What a key names

  defp find(ctx, key) do
    with @missing <- find_thread(ctx, key), do: find_chat(ctx, key)
  end

  defp find_thread(ctx, key) do
    with {:ok, id} <- Lifecycle.thread_id(key, ctx.session),
         query = from(t in Thread, as: :thread, where: t.id == ^id, where: ^reach(ctx)),
         %Thread{} = thread <- Repo.one(query) do
      {:ok, {thread, query}}
    else
      _none -> @missing
    end
  end

  # An agent's own chat has no thread row. It goes by the agent's slug or id, or chat:<id>.
  defp find_chat(ctx, key) do
    with true <- no_project_chat?(ctx.session),
         %Agent{} = agent <- key |> String.replace_prefix("chat:", "") |> Agents.get(),
         true <- Agents.tuckable?(agent) and seen?(ctx, agent) do
      {:ok, agent}
    else
      _hidden -> @missing
    end
  end

  defp seen?(_ctx, {%Thread{}, query}), do: Repo.exists?(query)

  defp seen?(ctx, %Agent{id: id}),
    do: not Context.work?(ctx) or ThreadGroups.domain({:agent, id}) != :personal

  defp key({%Thread{id: id}, _query}), do: {:thread, id}
  defp key(%Agent{id: id}), do: {:chat, id}

  defp no_project_chat?(%Session{kind: :chat, project_id: nil}), do: true
  defp no_project_chat?(_session), do: false

  defp reach(%{session: session} = ctx) do
    own = Lifecycle.scope(session)

    if no_project_chat?(session),
      do: dynamic([t], ^own or (is_nil(t.archived_at) and ^in_domain(ctx))),
      else: own
  end

  # The threads status.threads lists for this caller: a work one never reaches a personal
  # project's thread, nor a standalone one on a personal login.
  defp in_domain(ctx) do
    if Context.work?(ctx) do
      projects = from p in Project, where: p.domain == :personal, select: p.id

      login =
        from d in ProfileDomain,
          where: d.harness == parent_as(:thread).harness,
          where: d.profile == parent_as(:thread).profile,
          where: d.domain == :personal,
          select: 1

      dynamic(
        [t],
        (is_nil(t.project_id) and (is_nil(t.domain) or t.domain != :personal) and
           not exists(login)) or
          (not is_nil(t.project_id) and t.project_id not in subquery(projects))
      )
    else
      dynamic(true)
    end
  end

  ## What stays

  # The caller's own thread always works while it calls, so nothing holds it back.
  defp own?({%Thread{id: id}, _query}, session), do: id == session.thread_id
  defp own?(%Agent{}, _session), do: false

  defp mine?({%Thread{project_id: "" <> _ = id}, _query}, %{project_id: id}), do: true
  defp mine?(target, session), do: own?(target, session)

  @doc "Whether `target` may be put away by `look/1`, which is nil where nothing holds it back."
  def free(_target, nil), do: :ok

  def free(target, look) do
    with :ok <- unpinned(row(target)),
         "" <> _ = why <- look.busy[key(target)] do
      {:error, "Left alone. " <> why}
    else
      nil -> :ok
      pinned -> pinned
    end
  end

  defp row({thread, _query}), do: thread
  defp row(agent), do: agent

  @doc "Whether the locked row may be settled: a pin can have come since `look/1`."
  def unpinned(%{pinned_at: nil}), do: :ok
  def unpinned(_row), do: {:error, "Left alone. It is pinned."}

  @doc "Whether a settle with `look` puts away a reply the owner has not read."
  def unread?(_thread, nil), do: false
  def unread?(%Thread{id: id}, look), do: {:thread, id} in look.unread

  @doc """
  What holds a settle back: why each busy thread and chat stays, by its key, and which
  ones hold a reply the owner has not read. A hold they snoozed still counts. Nil for any
  other action.
  """
  def look("thread.settle") do
    rows = Presence.threads(Agents.list(include_archived: true))
    held = MapSet.new(Presence.pending_holds(:all, Hold.waiting()), &elem(&1, 0))
    own = for %{key: key, presence: at} <- rows, text = why(at), into: %{}, do: {key, text}

    %{
      busy:
        held
        |> starters()
        |> Map.merge(Map.new(held, &{&1, why(:waiting)}))
        |> Map.merge(own),
      unread: for(%{key: key, unread?: true} <- rows, into: MapSet.new(), do: key)
    }
  end

  def look(_action), do: nil

  # The threads that started a worker which is not done, read from the worker rows: the
  # sidebar has none for a start that failed, and leaves a starter that asked for no word
  # from its worker idle. A stopped worker is done, and so is a merged one that rests.
  defp starters(held) do
    refs = for {:worker, ref} <- held, do: ref
    stuck = Presence.stuck_ends()

    # Only these can be open, so the finished workers of all time are never read.
    open =
      from s in Session,
        where: s.kind == :worker,
        where: s.status != :ended or s.end_reason in ^stuck or s.ticket_ref in ^refs,
        select: s.ticket_ref

    newest =
      from(s in Session, where: s.kind == :worker and s.ticket_ref in subquery(open))
      |> Repo.newest([:ticket_ref])

    sessions =
      from(s in Session, where: s.id in subquery(newest))
      |> Repo.all()
      |> Map.new(&{&1.ticket_ref, &1})

    Repo.all(
      from w in Worker,
        join: starter in Session,
        on: starter.id == w.started_by_session_id,
        where: is_nil(w.stopped_at) and w.status != :dequeued,
        where: w.status in [:queued, :starting, :failed] or w.ticket_ref in ^Map.keys(sessions),
        select: {starter, w}
    )
    |> Enum.flat_map(fn {starter, %{ticket_ref: ref} = worker} ->
      why = worker_why(worker, sessions[ref], {:worker, ref} in held)
      if why, do: [{Presence.key(starter), why}], else: []
    end)
    |> Map.new()
  end

  defp worker_why(_worker, _session, true),
    do: "A worker it started waits for #{Identity.display_name()}."

  defp worker_why(%{status: :failed}, _session, _waits?),
    do: "A worker it started did not start."

  defp worker_why(%{status: status}, _session, _waits?) when status in [:queued, :starting],
    do: "A worker it started is not done."

  defp worker_why(worker, session, _waits?) do
    case Presence.of_worker(session, worker) do
      :stuck -> "A worker it started is stuck."
      :off -> nil
      :idle when worker.stage == :merged -> nil
      _live -> "A worker it started is not done."
    end
  end

  defp why(:working), do: "It is working."
  defp why(:waiting), do: "It waits for #{Identity.display_name()}."
  defp why(:stuck), do: "It stopped before it was done."
  defp why(_quiet), do: nil

  ## The change

  defp put(ctx, action, {%Thread{}, query} = target, look),
    do: Lifecycle.write(ctx, action, query, permit: &permit(ctx, target, &1, look))

  defp put(ctx, action, %Agent{} = agent, look) do
    case tuck(action, agent, ctx.actor, &permit(ctx, agent, &1, look)) do
      {:ok, agent} ->
        {:ok,
         %{
           key: "chat:" <> agent.id,
           title: agent.name,
           archived: false,
           settled: agent.settled_at != nil
         }}

      {:error, :not_tuckable} ->
        @missing

      {:error, text} when is_binary(text) ->
        {:error, text}

      {:error, _reason} ->
        {:error, "The chat could not be changed."}
    end
  end

  # Asked with the row locked: whether the caller may still see it comes first.
  defp permit(ctx, target, locked, look) do
    cond do
      not seen?(ctx, target) -> @missing
      look -> unpinned(locked)
      true -> :ok
    end
  end

  defp tuck("thread.settle", agent, actor, permit), do: Agents.settle(agent, actor, permit)
  defp tuck("thread.unsettle", agent, actor, permit), do: Agents.unsettle(agent, actor, permit)
end
