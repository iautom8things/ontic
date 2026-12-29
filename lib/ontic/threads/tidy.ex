defmodule Ontic.Threads.Tidy do
  @moduledoc """
  Settle and unsettle as agents call them, one thread or many at once
  (ontic.tools.thread_tidy).

  Every agent reaches what `Ontic.Threads.Lifecycle.scope/1` gives it. A chat with no
  project, such as the chief of staff's or a standalone thread, also reaches every open
  thread and every agent's own chat on this machine that its domain may see. The session's
  own row says whether it is one, never the agent's name.

  Outside the caller's own threads, and in a call that names many, a settle leaves alone
  whatever is pinned, works or waits for the owner. One read of the rows the sidebar draws
  (`Ontic.Agents.Presence.threads/1`) says so for the whole call. A turn that starts right
  after that read still shows, since a settled row that works or waits stays in the lists.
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
    with {:ok, target} <- find(ctx, key),
         :ok <- free(action, target, not mine?(target, ctx.session) && blocked(action)),
         do: put(ctx, action, target)
  end

  @doc """
  Settles or unsettles each of `keys`. One that is left alone never stops the rest: the
  answer lists what changed, and each one left alone with why.
  """
  @spec many(Context.t(), action(), [String.t()]) :: {:ok, map()}
  def many(ctx, action, keys) do
    blocked = blocked(action)

    {done, left} =
      keys
      |> Enum.uniq()
      |> Enum.map(fn key ->
        with {:ok, target} <- find(ctx, key),
             :ok <- free(action, target, not own?(target, ctx.session) && blocked),
             {:ok, changed} <- put(ctx, action, target) do
          {:ok, %{thread: key, title: changed.title}}
        else
          {:error, why} -> {:error, %{thread: key, why: why}}
        end
      end)
      |> Enum.split_with(&match?({:ok, _}, &1))

    done_as = if action == "thread.settle", do: :settled, else: :unsettled
    {:ok, %{done_as => Enum.map(done, &elem(&1, 1)), left_alone: Enum.map(left, &elem(&1, 1))}}
  end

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
         true <- Agents.tuckable?(agent),
         false <- Context.work?(ctx) and ThreadGroups.domain({:agent, agent.id}) == :personal do
      {:ok, agent}
    else
      _hidden -> @missing
    end
  end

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
        (is_nil(t.project_id) and not exists(login)) or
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

  defp free("thread.unsettle", _target, _blocked), do: :ok
  defp free(_settle, _target, false), do: :ok

  defp free(_settle, target, blocked) do
    {row, key} =
      case target do
        {%Thread{id: id} = thread, _query} -> {thread, {:thread, id}}
        %Agent{id: id} = agent -> {agent, {:chat, id}}
      end

    case if(row.pinned_at, do: "It is pinned.", else: blocked[key]) do
      nil -> :ok
      why -> {:error, "Left alone. " <> why}
    end
  end

  # Why each busy thread and chat stays, by its key. A hold the owner snoozed still counts,
  # and so does a worker that waits or got stuck, for the thread that started it.
  defp blocked("thread.unsettle"), do: %{}

  defp blocked("thread.settle") do
    rows = Presence.threads(Agents.list(include_archived: true))

    held =
      for {key, _hold} <- Presence.pending_holds(:all, Hold.waiting()),
          into: %{},
          do: {key, why(:waiting)}

    own = for %{key: key, presence: at} <- rows, text = why(at), into: %{}, do: {key, text}

    rows |> workers() |> Map.merge(held) |> Map.merge(own)
  end

  defp workers(rows) do
    at = for %{kind: :worker, presence: at, ref: ref} <- rows, into: %{}, do: {ref, at}
    refs = for {ref, at} <- at, at in [:waiting, :stuck], do: ref

    Repo.all(
      from w in Worker,
        join: s in Session,
        on: s.id == w.started_by_session_id,
        where: w.ticket_ref in ^refs,
        select: {w.ticket_ref, s}
    )
    |> Map.new(fn {ref, starter} -> {Presence.key(starter), worker_why(at[ref])} end)
  end

  defp why(:working), do: "It is working."
  defp why(:waiting), do: "It waits for #{Identity.display_name()}."
  defp why(:stuck), do: "It stopped before it was done."
  defp why(_quiet), do: nil

  defp worker_why(:waiting), do: "A worker it started waits for #{Identity.display_name()}."
  defp worker_why(:stuck), do: "A worker it started is stuck."

  ## The change

  defp put(ctx, action, {%Thread{}, query}), do: Lifecycle.write(ctx, action, query)

  defp put(ctx, action, %Agent{} = agent) do
    case tuck(action, agent, ctx.actor) do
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

      {:error, _reason} ->
        {:error, "The chat could not be changed."}
    end
  end

  defp tuck("thread.settle", agent, actor), do: Agents.settle(agent, actor)
  defp tuck("thread.unsettle", agent, actor), do: Agents.unsettle(agent, actor)
end
