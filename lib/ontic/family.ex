defmodule Ontic.Family do
  @moduledoc """
  What an agent started and what that started, at any depth
  (ontic.helpers.stop_what_it_started).

  Stop ends one turn. `below/2` names what the session's thread started that
  still runs, so the page can offer to stop that too, and `stop/2` stops it:

    * a helper, also one that waits in line, ends;
    * a flow run is cancelled with its steps;
    * a worker ends or leaves the queue, and its worktree and branch stay;
    * a thread it opened loses its turn and stays open. One that the owner wrote in
      is theirs, so it does not count, and neither does what it started.

  Nothing else is touched. A stopped agent sends its parent no answer, because
  that would start the turn that was just stopped. The parent reads what was
  stopped with its next prompt (`tell/3`). A helper on a linked machine counts too
  (`Ontic.Helpers.Away`) and ends there. Other agents on linked machines are not in
  this record, so they run on.
  """
  import Ecto.Query

  alias Ontic.{Context, Flows, Helpers, Repo, Runtime, Workers}
  alias Ontic.Flows.{Run, Step}
  alias Ontic.Helpers.Away
  alias Ontic.Runtime.Inbox
  alias Ontic.Runtime.Inbox.Row
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Threads.Thread
  alias Ontic.Workers.Worker

  @type member :: %{
          required(:kind) => :helper | :away | :flow | :worker | :thread,
          required(:id) => String.t(),
          required(:name) => String.t(),
          required(:waits?) => boolean(),
          optional(atom()) => term()
        }

  @live [:starting, :running, :waiting]
  # An agent can start another while its parent is being stopped.
  @rounds 3

  @doc "The ids of the sessions that carried the same thread, chat or worker as `session`."
  @spec line(Session.t()) :: [String.t()]
  def line(%Session{id: id} = session) do
    same =
      case session do
        %Session{thread_id: thread} when is_binary(thread) ->
          dynamic([s], s.thread_id == ^thread)

        %Session{kind: :worker, ticket_ref: ref} when is_binary(ref) ->
          dynamic([s], s.kind == :worker and s.ticket_ref == ^ref)

        %Session{kind: :chat, agent_id: agent} ->
          dynamic([s], s.agent_id == ^agent and s.kind == :chat and is_nil(s.thread_id))

        _alone ->
          dynamic([s], s.id == ^id)
      end

    Repo.all(from s in Session, where: ^same, select: s.id)
  end

  @doc """
  What the thread of session `id` started and still runs, an agent before the ones
  it started. `only: :helper` keeps its helpers and what those started. `see`, a function,
  keeps the members it answers true for, such as those a linked machine may know of.
  """
  @spec below(String.t(), keyword()) :: [member()]
  def below(id, opts \\ []) do
    case Repo.get(Session, id) do
      nil ->
        []

      session ->
        ids = line(session)
        kinds = if only = opts[:only], do: [only], else: [:flow, :worker, :thread, :helper]
        members = walk(ids, MapSet.new(ids), kinds)
        if see = opts[:see], do: Enum.filter(members, see), else: members
    end
  end

  @doc "Stops what `below/2` names. Answers how many stopped and what still runs."
  @spec stop(String.t(), keyword()) :: {non_neg_integer(), [member()]}
  def stop(id, opts \\ []), do: stop(id, opts, @rounds, MapSet.new())

  defp stop(id, opts, rounds, seen) do
    members = below(id, opts)

    if members == [] or rounds == 0 do
      left = MapSet.new(members, &{&1.kind, &1.id})
      {seen |> MapSet.difference(left) |> MapSet.size(), members}
    else
      # Each stop frees a place, so what waits in line goes first and never starts.
      members |> Enum.sort_by(&(not &1.waits?)) |> Enum.each(&stop_member/1)
      stop(id, opts, rounds - 1, MapSet.union(seen, MapSet.new(members, &{&1.kind, &1.id})))
    end
  end

  defp stop_member(%{kind: :helper, id: id}), do: Helpers.stop(id)
  defp stop_member(%{kind: :away, id: id}), do: Away.stop(id)
  defp stop_member(%{kind: :flow, id: id}), do: Flows.cancel_run(id, Flows.owner_reason())
  defp stop_member(%{kind: :worker, id: ref}), do: Workers.stop(Workers.owner(), ref, quiet: true)
  defp stop_member(%{kind: :thread, session_id: id}), do: Runtime.stop_turn(id)

  defp walk([], _seen, _kinds), do: []

  defp walk(ids, seen, kinds) do
    {members, next} = kinds |> Enum.map(&started(&1, ids)) |> Enum.unzip()
    next = next |> Enum.concat() |> Enum.uniq() |> Enum.reject(&(&1 in seen))

    Enum.concat(members) ++
      walk(next, MapSet.union(seen, MapSet.new(next)), [:flow, :worker, :thread, :helper])
  end

  # What sessions `ids` started of one kind: the ones that run, and the sessions of all.
  defp started(:helper, ids) do
    steps = from st in Step, where: not is_nil(st.session_id), select: st.session_id

    helpers =
      Repo.all(
        from s in Session,
          where: s.kind == :helper and s.parent_session_id in ^ids,
          where: s.id not in subquery(steps),
          order_by: [asc: s.inserted_at]
      )

    members =
      for s <- helpers, helper_runs?(s) do
        %{kind: :helper, id: s.id, name: helper_name(s), waits?: s.status == :starting}
      end

    {members ++ away(ids), Enum.map(helpers, & &1.id)}
  end

  defp started(:flow, ids) do
    runs = Repo.all(from r in Run, where: r.parent_session_id in ^ids, order_by: r.inserted_at)
    run_ids = Enum.map(runs, & &1.id)

    steps =
      Repo.all(
        from st in Step,
          where: st.flow_run_id in ^run_ids and not is_nil(st.session_id),
          select: st.session_id
      )

    active = Run.active_statuses()

    members =
      for r <- runs, r.status in active do
        %{kind: :flow, id: r.id, name: ~s(the flow "#{r.title}"), waits?: r.status == :queued}
      end

    {members, steps}
  end

  defp started(:worker, ids) do
    workers =
      Repo.all(
        from w in Worker, where: w.started_by_session_id in ^ids, order_by: [asc: w.inserted_at]
      )

    members =
      for w <- workers, is_nil(w.stopped_at) and worker_runs?(w) do
        %{
          kind: :worker,
          id: w.ticket_ref,
          name: "the worker on #{w.ticket_ref}",
          waits?: w.status != :started
        }
      end

    sessions = Enum.flat_map(workers, &[&1.session_id | &1.session_ids])
    {members, Enum.reject(sessions, &is_nil/1)}
  end

  defp started(:thread, ids) do
    opened =
      from r in Row,
        join: s in Session,
        on: s.id == r.session_id,
        where: r.via == ^Ontic.ThreadGroups.Open.via() and r.sender_session_id in ^ids,
        where: is_nil(r.sender_instance) and not is_nil(s.thread_id),
        select: s.thread_id

    owned =
      from r in Row,
        join: s in Session,
        on: s.id == r.session_id,
        where: r.by == :owner and not is_nil(s.thread_id),
        select: s.thread_id

    sessions =
      Repo.all(
        from s in Session,
          join: t in Thread,
          on: t.id == s.thread_id,
          where: t.id in subquery(opened) and t.id not in subquery(owned),
          order_by: [asc: s.inserted_at],
          select: {s.id, s.status, t.id, t.title}
      )

    members =
      for {id, status, thread, title} <- sessions, status in @live do
        name = ~s(the thread "#{title}")
        %{kind: :thread, id: thread, session_id: id, name: name, waits?: false}
      end

    {members, Enum.map(sessions, &elem(&1, 0))}
  end

  # Those it asked on other machines. `label` leaves out which.
  defp away(ids) do
    for row <- Away.open(ids) do
      %{
        kind: :away,
        id: row.id,
        name: Away.name(row),
        label: row.label || "a helper",
        domain: row.domain,
        waits?: false
      }
    end
  end

  defp helper_name(session), do: session.title || Helpers.label(session)

  defp helper_runs?(%Session{status: status, council_outcome: outcome})
       when status in @live or (outcome == :running and status != :ended),
       do: true

  # Idle, and it owes its answer or has a message to read: it goes on by itself.
  defp helper_runs?(%Session{status: :idle} = session),
    do: (is_nil(session.council_id) and Helpers.owed?(session)) or Inbox.waiting(session.id) != []

  defp helper_runs?(_ended), do: false

  defp worker_runs?(%Worker{status: status}) when status in [:queued, :starting], do: true

  defp worker_runs?(%Worker{status: :started, session_id: id}) when is_binary(id) do
    case Repo.get(Session, id) do
      %Session{status: status} when status in @live -> true
      %Session{status: :idle} -> Inbox.waiting(id) != [] or Helpers.Open.recorded(id) != []
      _ended -> false
    end
  end

  defp worker_runs?(_worker), do: false

  ## What the parent reads

  @doc """
  `prompt` with what the owner stopped since the turn before turn `seq`, of what
  `session` started itself. Without it the agent would wait for these answers.
  """
  @spec tell(map(), Session.t(), pos_integer(), [term()]) :: map()
  def tell(prompt, session, seq, skills \\ [])

  def tell(prompt, session, seq, skills) when seq > 1 do
    with :prompt <- Ontic.Commands.route(prompt.text, session.harness, skills),
         %DateTime{} = since <- turn_before(session.id, seq),
         [_ | _] = names <- stopped(session.id, since) do
      lines = [
        "## #{Ontic.Identity.display_name()} stopped agents you started",
        "These send no answer. Start them again only when you are asked to."
        | Enum.map(names, &"- #{&1}")
      ]

      %{prompt | context: Context.add(prompt.context, lines)}
    else
      _nothing -> prompt
    end
  end

  def tell(prompt, _session, _seq, _skills), do: prompt

  defp turn_before(id, seq) do
    Repo.one(
      from t in Turn,
        where: t.session_id == ^id and t.seq < ^seq,
        order_by: [desc: t.seq],
        limit: 1,
        select: t.started_at
    )
  end

  defp stopped(id, since) do
    helpers =
      Repo.all(
        from s in Session,
          where: s.kind == :helper and s.parent_session_id == ^id and s.status == :ended,
          where: s.end_reason == :ended_by_owner and s.ended_at > ^since,
          order_by: [asc: s.inserted_at]
      )

    flows =
      Repo.all(
        from r in Run,
          where: r.parent_session_id == ^id and r.status == :cancelled,
          where: r.finished_at > ^since and r.error == ^Flows.owner_reason(),
          select: r.title
      )

    workers =
      Repo.all(
        from w in Worker,
          where: w.started_by_session_id == ^id and w.stopped_at > ^since,
          where: is_nil(w.stopped_by_agent_id) and w.notify_starter == false,
          select: w.ticket_ref
      )

    for(s <- helpers, untold?(s), do: "#{helper_name(s)} (#{Helpers.thread_url(s.id)})") ++
      Enum.map(Away.stopped(id, since), &Away.name/1) ++
      Enum.map(flows, &~s(the flow "#{&1}")) ++ Enum.map(workers, &"the worker on #{&1}")
  end

  defp untold?(%Session{council_id: nil} = helper), do: Helpers.owed?(helper)

  defp untold?(%Session{council_id: id}),
    do: not Repo.exists?(from r in Row, where: r.message_id == ^Helpers.council_message_id(id))
end
