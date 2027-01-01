defmodule Ontic.Threads.Lineage do
  @moduledoc """
  Who started a conversation and what it started (ontic.web.threads.req.lineage).

  `for_thread/2` reads it off the rows the sidebar draws, so it knows every machine and shows
  nothing the sidebar would not. `record/2` adds what has no row: what is over, a worker that
  waits for its start, and a starter that was put away.

  A conversation goes by its key: `chat:<agent id>`, `thread:<id>`, `worker:<ref>` or
  `helper:<session id>`, with `<machine>:` before another machine's.
  """
  import Ecto.Query
  import Ontic.Threads.Thread, only: [own_domain: 2]
  import Ontic.Repo.Dialect, only: [json_text: 2, one_of: 2]

  alias Ontic.Agents.{Agent, Presence}
  alias Ontic.Bw.Opened
  alias Ontic.Domains.ProfileDomain
  alias Ontic.Fleet.RemoteNotify
  alias Ontic.Flows.{Run, Step}
  alias Ontic.Harness.Models
  alias Ontic.{Helpers, Repo}
  alias Ontic.Ops.HostTelemetry.Working
  alias Ontic.Projects.Project
  alias Ontic.Sessions.Session
  alias Ontic.Threads.{Starter, Thread}
  alias Ontic.Workers.Worker
  alias OnticWeb.Peer.Scope

  @typedoc """
  One of them. `host` is the machine it is on, nil for this one, `model` the model and effort in
  words and `since` when it began what it does now. One that is over has its `outcome` in a word
  and `at`, when it ended. One that is known by its name alone has no `path`.

  A flow has its `mode` and its `phases`, the steps that run together, each with its members.
  """
  @type member :: %{
          optional(:mode) => :sequential | :parallel | :fan_out_join,
          optional(:phases) => [%{name: String.t(), state: atom(), members: [member()]}],
          key: String.t(),
          kind: :chat | :thread | :worker | :helper | :flow,
          name: String.t(),
          host: String.t() | nil,
          harness: atom() | nil,
          model: String.t() | nil,
          presence: Presence.t() | :queued | :snoozed | nil,
          since: DateTime.t() | nil,
          outcome: String.t() | nil,
          at: DateTime.t() | nil,
          path: String.t() | nil
        }

  @busy [:waiting, :working, :stuck]
  @page 20

  ## What the sidebar's rows say

  @doc """
  The one that started `key`, what runs of what it started and what is idle, from `rows`
  (`OnticWeb.RailList.placed/3`).
  """
  @spec for_thread(String.t(), [map()]) :: %{
          parent: member() | nil,
          running: [member()],
          idle: [member()]
        }
  def for_thread(key, rows) do
    own = Enum.find(rows, &(&1.key == key))
    from = own && started_from(own)

    helpers =
      for %{presence: presence} = helper <- (own && own[:helpers]) || [], presence in @busy do
        helper
        |> member(:helper)
        |> Map.merge(%{key: helper_key(helper, own[:instance]), host: own[:instance]})
      end

    {running, idle} =
      rows
      |> Enum.filter(&(&1.key != key and started_from(&1) == key))
      |> Enum.sort_by(&{unix(&1[:created_at]), &1.label})
      |> Enum.map(&member(&1, kind(&1.key)))
      |> Enum.split_with(&(&1.presence in @busy))

    %{parent: parent(from, own, rows), running: running ++ helpers, idle: idle}
  end

  # As the other keys, so that its machine knows it when it is asked what it does.
  defp helper_key(helper, nil), do: "helper:" <> helper.slug
  defp helper_key(helper, machine), do: machine <> ":helper:" <> helper.id

  # The lead a row falls to for want of its own starter is no answer.
  defp started_from(row), do: row[:opened_by] || row[:source]

  defp parent(from, own, rows) do
    case Enum.find(rows, &(from != nil and &1.key == from)) do
      nil -> known_by_name(own)
      row -> member(row, kind(row.key))
    end
  end

  defp known_by_name(%{starter_name: name, key: key}) when is_binary(name),
    do: %{blank("starter:" <> key, :chat, name) | path: nil}

  defp known_by_name(_none), do: nil

  defp member(row, kind) do
    %{
      blank(row[:key] || row.slug, kind, row[:title] || row.label)
      | host: row[:instance],
        harness: row[:harness],
        model: row[:runs],
        presence: row.presence,
        since: if(row.presence == :working, do: row[:last_active_at]),
        path: row.path
    }
  end

  defp blank(key, kind, name) do
    %{
      key: key,
      kind: kind,
      name: name,
      host: nil,
      harness: nil,
      model: nil,
      presence: nil,
      since: nil,
      outcome: nil,
      at: nil,
      path: nil
    }
  end

  defp kind(key) do
    case Regex.run(~r/(?:\A|:)(chat|thread|worker):/, key, capture: :all_but_first) do
      ["worker"] -> :worker
      ["chat"] -> :chat
      _thread -> :thread
    end
  end

  defp unix(nil), do: 0
  defp unix(at), do: DateTime.to_unix(at, :microsecond)

  ## What this machine's record says

  @doc """
  What the record of this machine holds of `key`: its `parent`, those `waiting` for their start
  or until a time with the flows that run, and the newest `completed` of `total`.

  `only` keeps one domain, or for a link what it reads by (`Scope.reach/1`). What has no domain shows as well, unless the reader is `linked`: a link
  hears of nothing that is not of its domain, not even as a count.
  """
  @spec record(String.t(), keyword()) :: %{
          parent: member() | nil,
          waiting: [member()],
          completed: [member()],
          total: non_neg_integer()
        }
  def record(key, opts \\ []) do
    limit = opts[:limit] || @page
    wall = {opts[:only] || :all, opts[:linked] == true}

    {parent, waiting, workers, threads, helpers, flows} =
      Repo.read_many([
        fn -> key |> starter() |> known(wall) end,
        fn -> queued(key, wall) ++ snoozed(key, wall) ++ running_flows(key, wall) end,
        fn -> page(workers(key, wall), limit, &worker/1) end,
        fn -> page(threads(key, wall), limit, &thread/1) end,
        fn -> page(helpers(key, wall), limit, &helper/1) end,
        fn ->
          with(
            {rows, total} <- page(flows(key, wall), limit, & &1),
            do: {with_phases(rows), total}
          )
        end
      ])

    done = [workers, threads, helpers, flows]

    %{
      parent: parent,
      waiting: waiting,
      completed:
        done
        |> Enum.flat_map(&elem(&1, 0))
        |> Enum.sort_by(&{unix(&1.at), &1.name}, :desc)
        |> Enum.take(limit),
      total: done |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    }
  end

  @doc "How many completed ones a page of `record/2` holds."
  @spec page() :: pos_integer()
  def page, do: @page

  # Each query orders by when it ended and counts all it matches beside each row.
  defp page(query, limit, fun) do
    rows = query |> limit(^limit) |> Repo.all()
    {Enum.map(rows, &fun.(&1.row)), if(rows == [], do: 0, else: hd(rows).total)}
  end

  @doc """
  What the conversations of `keys` on this machine do now, in the words of
  `Ontic.Ops.HostTelemetry.Working.step/2`. Only those whose turn runs answer, and with `only`
  only those that a link which reads by it may know of (`Scope.known/3`).
  """
  @spec doing([String.t()], Scope.reach()) :: %{String.t() => String.t()}
  def doing(keys, only \\ nil) do
    ids = &for key <- keys, [&1, id] <- [String.split(key, ":", parts: 2)], uuid?(id), do: id
    {chats, threads, helpers} = {ids.("chat"), ids.("thread"), ids.("helper")}

    sessions =
      Repo.all(
        from s in Session,
          where: s.status == :running,
          where:
            (s.kind == :chat and one_of(s.thread_id, ^threads)) or
              (s.kind == :chat and is_nil(s.thread_id) and one_of(s.agent_id, ^chats)) or
              (s.kind == :helper and one_of(s.id, ^helpers))
      )

    sessions = if only, do: Scope.known(:session, sessions, only), else: sessions
    doing = Working.doing(sessions)

    for s <- sessions,
        {"" <> _ = words, _command?} <- [doing[s.id]],
        into: %{},
        do: {key(s), words}
  end

  defp uuid?(id), do: match?({:ok, _id}, Ecto.UUID.cast(id))

  defp key(%Session{kind: :helper, id: id}), do: "helper:" <> id
  defp key(%Session{thread_id: "" <> _ = id}), do: "thread:" <> id
  defp key(%Session{agent_id: id}), do: "chat:" <> id

  # The sessions that carried the conversation `key`.
  defp sessions("thread:" <> id), do: from(s in Session, where: s.thread_id == ^id)
  defp sessions("helper:" <> id), do: from(s in Session, where: s.id == ^id)

  defp sessions("worker:" <> ref),
    do: from(s in Session, where: s.kind == :worker and s.ticket_ref == ^ref)

  defp sessions({:workers, refs}),
    do: from(s in Session, where: s.kind == :worker and one_of(s.ticket_ref, ^refs))

  defp sessions("chat:" <> id),
    do: from(s in Session, where: s.agent_id == ^id and s.kind == :chat and is_nil(s.thread_id))

  defp sessions(_elsewhere), do: from(s in Session, where: false)

  # In an opened thread each session counts that belongs to opened projects alone.
  defp askers(key, {{:opened, _only} = reach, true}) do
    ids = for s <- Scope.known(:session, key |> sessions() |> Repo.all(), reach), do: s.id
    from s in Session, where: one_of(s.id, ^ids), select: s.id
  end

  # A link hears of nothing that a session of the other domain asked for.
  defp askers(key, {only, true}) when only != :all do
    own =
      from s in sessions(key),
        left_join: p in Project,
        on: p.id == s.project_id,
        where: ^own_run(key, only)

    ids = for s <- own |> Repo.all() |> Scope.of_domain(only), do: s.id
    from s in Session, where: one_of(s.id, ^ids), select: s.id
  end

  defp askers(key, _wall), do: from(s in sessions(key), select: s.id)

  # As the pages of a linked thread have it: a run in the project the conversation is in now, or
  # one of the link's domain on a login of it. What a worker is of, its own row says.
  defp own_run(key, only) do
    here =
      dynamic([s, p], coalesce(p.domain, s.domain) == type(^only, s.domain) and s.domain == ^only)

    case key do
      "worker:" <> _ref -> dynamic([s], is_nil(s.project_id) or ^here)
      {:workers, _refs} -> dynamic([s], is_nil(s.project_id) or ^here)
      "thread:" <> id -> in_project(Repo.get(Thread, id), here)
      _chat_or_helper -> here
    end
  end

  defp in_project(%{project_id: "" <> _ = id}, here),
    do: dynamic([s], s.project_id == ^id or ^here)

  defp in_project(_none, here), do: here

  # What of `query`, whose first binding is of `kind`, the reader may know of. It comes after the
  # conditions, since an opened thread asks for each row that they leave.
  defp of_domain(query, _kind, {:all, _linked?}), do: query

  defp of_domain(query, kind, {{:opened, _only} = reach, true}) do
    rows = query |> exclude(:select) |> exclude(:order_by) |> Repo.all()
    ids = for row <- Scope.known(kind, rows, reach), do: row.id
    from row in query, where: one_of(row.id, ^ids)
  end

  defp of_domain(query, _kind, {only, true}),
    do: from([domain: d] in query, where: d.domain == ^only)

  defp of_domain(query, _kind, {only, false}),
    do: from([domain: d] in query, where: is_nil(d.domain) or d.domain == ^only)

  ### Workers

  @doc """
  The refs of the tickets of the conversation `key`: its own as a worker, then those it opened or
  started a worker on, the newest first. `opts` are `record/2`'s.
  """
  @spec tickets(String.t(), keyword()) :: [String.t()]
  def tickets(key, opts \\ []) do
    wall = {opts[:only] || :all, opts[:linked] == true}
    limit = opts[:limit] || @page

    started =
      from [worker: w] in started_workers(key, wall),
        order_by: [desc: w.inserted_at],
        limit: ^limit,
        select: {w.ticket_ref, w.inserted_at}

    askers = askers(key, wall)

    opened =
      from o in Opened,
        where: o.session_id in subquery(askers) or o.session_id in subquery(helpers_of(askers)),
        order_by: [desc: o.inserted_at],
        limit: ^limit,
        select: {o.ticket_id, o.inserted_at}

    own = with "worker:" <> ref <- key, do: [ref], else: (_other -> [])
    found = Enum.sort_by(Repo.all(started) ++ Repo.all(opened), &unix(elem(&1, 1)), :desc)
    Enum.uniq(own ++ Enum.map(found, &elem(&1, 0)))
  end

  @doc """
  The sessions that carried the conversation `key`, those of every helper it asked and those of
  every worker it started, also through one of them, as far as this machine holds them. `away`
  names those that one of these sessions started on another machine. `opts` are `record/2`'s.
  """
  @spec family(String.t(), keyword()) :: %{
          own: [Ecto.UUID.t()],
          helpers: [Ecto.UUID.t()],
          workers: [Ecto.UUID.t()],
          away: [%{machine: String.t(), kind: :helper | :worker, id: String.t()}]
        }
  def family(key, opts \\ []) do
    wall = {opts[:only] || :all, opts[:linked] == true}
    own = key |> askers(wall) |> Repo.all()
    found = family(own, wall, MapSet.new(own), %{helpers: [], workers: []})
    all = own ++ found.helpers ++ found.workers
    Map.merge(found, %{own: own, away: away(all, wall)})
  end

  @doc """
  The conversations that `sessions` belong to, each key with the sessions that carried it and those
  of its helpers. A helper belongs to the conversation it works for. `opts` are `record/2`'s.
  """
  @spec conversations([Ecto.UUID.t()], keyword()) :: %{String.t() => [Ecto.UUID.t()]}
  def conversations(sessions, opts \\ []) do
    wall = {opts[:only] || :all, opts[:linked] == true}

    asked =
      from s in Session,
        where: one_of(s.id, ^sessions) and s.kind == :helper,
        select: coalesce(s.root_session_id, s.parent_session_id)

    carried = from s in Session, where: one_of(s.id, ^sessions) or s.id in subquery(asked)

    for s <- Repo.all(carried), s.kind != :helper, uniq: true, into: %{} do
      key = key_of(s)
      askers = askers(key, wall)

      helpers =
        from(h in Session,
          as: :domain,
          where: h.kind == :helper,
          where: coalesce(h.root_session_id, h.parent_session_id) in subquery(askers),
          select: h.id
        )
        |> of_domain(:session, wall)

      {key, Repo.all(askers) ++ Repo.all(helpers)}
    end
  end

  @doc "The key of the conversation that `session`, which is no helper, carried."
  @spec key_of(Session.t()) :: String.t()
  def key_of(%{kind: :worker, ticket_ref: ref}), do: "worker:#{ref}"
  def key_of(session), do: key(session)

  @doc "The keys of the conversations that lead a project."
  @spec leading() :: MapSet.t(String.t())
  def leading do
    from(p in Project,
      left_join: t in Thread,
      on: t.id == p.lead_thread_id and t.project_id == p.id and is_nil(t.archived_at),
      where: not is_nil(t.id) or not is_nil(p.lead_agent_id),
      select: {t.id, p.lead_agent_id}
    )
    |> Repo.all()
    |> MapSet.new(fn
      {nil, agent} -> "chat:" <> agent
      {thread, _agent} -> "thread:" <> thread
    end)
  end

  @doc "Whether the conversation `key` leads a project."
  @spec leads?(String.t()) :: boolean()
  def leads?(key), do: Repo.exists?(led(key))

  # A start that never ran there, as `Ontic.Fleet.Starters` has it, is none.
  defp away(ids, wall) do
    workers =
      from w in RemoteNotify,
        where: one_of(w.starter_session_id, ^ids),
        where: is_nil(w.last_state) or w.last_state not in ["lost", "replaced"],
        distinct: true,
        select: %{machine: w.peer, kind: :worker, id: w.ticket_ref}

    helpers =
      from h in Helpers.Away,
        where: one_of(h.parent_session_id, ^ids) and not is_nil(h.session_id),
        select: %{machine: h.instance, kind: :helper, id: type(h.session_id, :string)}

    for query <- [workers, helpers], row <- query |> away_of(wall) |> Repo.all(), do: row
  end

  defp away_of(query, {{:opened, only}, linked?}), do: away_of(query, {only || :all, linked?})
  defp away_of(query, {:all, _linked?}), do: query
  defp away_of(query, {only, _linked?}), do: where(query, [row], row.domain == ^only)

  defp family([], _wall, _seen, found), do: found

  defp family(ids, wall, seen, found) do
    helpers =
      from(h in Session,
        as: :domain,
        where: h.kind == :helper and one_of(h.parent_session_id, ^ids)
      )
      |> of_domain(:session, wall)
      |> select([h], h.id)
      |> Repo.all()
      |> Enum.reject(&(&1 in seen))

    refs =
      any_worker()
      |> where([worker: w], one_of(w.started_by_session_id, ^ids))
      |> of_domain(:worker, wall)
      |> select([worker: w], w.ticket_ref)
      |> Repo.all()

    workers =
      if refs == [],
        do: [],
        else: {:workers, refs} |> askers(wall) |> Repo.all() |> Enum.reject(&(&1 in seen))

    found = %{helpers: helpers ++ found.helpers, workers: workers ++ found.workers}
    family(helpers ++ workers, wall, MapSet.union(seen, MapSet.new(helpers ++ workers)), found)
  end

  # A worker that a helper started belongs to the conversation the helper works for.
  defp started_workers(key, wall) do
    askers = askers(key, wall)

    any_worker()
    |> where(^by_starter(key, askers, helpers_of(askers)))
    |> of_domain(:worker, wall)
  end

  defp helpers_of(askers) do
    from h in Session,
      where: h.kind == :helper,
      where: coalesce(h.root_session_id, h.parent_session_id) in subquery(askers),
      select: h.id
  end

  defp any_worker do
    domains =
      from w in Worker,
        left_join: p in Project,
        on: p.id == w.project_id,
        select: %{id: w.id, domain: type(coalesce(p.domain, w.domain), w.domain)}

    from(w in Worker,
      as: :worker,
      join: d in subquery(domains),
      as: :domain,
      on: d.id == w.id,
      left_join: s in Session,
      as: :session,
      on: s.id == w.session_id
    )
  end

  defp by_starter(key, askers, helpers) do
    case Regex.run(~r/\A([^:]+):((?:chat|thread|worker):.+)\z/, key, capture: :all_but_first) do
      [machine, there] ->
        dynamic(
          [worker: w],
          json_text(w.started_by_remote, "peer") == ^machine and
            json_text(w.started_by_remote, "conversation") == ^there
        )

      nil ->
        dynamic(
          [worker: w],
          w.started_by_session_id in subquery(askers) or
            w.started_by_session_id in subquery(helpers)
        )
    end
  end

  defp workers(key, wall) do
    from [worker: w, session: s] in started_workers(key, wall),
      where: w.status not in [:queued, :starting],
      where: w.status != :started or not is_nil(w.stopped_at) or s.status == :ended,
      order_by: [desc: coalesce(coalesce(w.stopped_at, s.ended_at), w.updated_at)],
      select: %{row: {w, s}, total: over(count(w.id))}
  end

  defp queued(key, wall) do
    from([worker: w, session: s] in started_workers(key, wall),
      where: w.status in [:queued, :starting] and is_nil(w.stopped_at),
      order_by: [asc: w.inserted_at],
      select: {w, s}
    )
    |> Repo.all()
    |> Enum.map(fn {w, _s} = row ->
      %{worker(row) | presence: :queued, outcome: nil, at: nil, since: w.queued_at}
    end)
  end

  defp worker({w, s}) do
    %{
      blank("worker:" <> w.ticket_ref, :worker, w.title || w.ticket_ref)
      | harness: (s && s.harness) || w.harness,
        model: Models.with_effort((s && s.model) || w.model, (s && s.effort) || w.effort),
        outcome: worker_word(w, s),
        at: w.stopped_at || (s && s.ended_at) || w.updated_at,
        path: "/chat/" <> w.ticket_ref
    }
  end

  defp worker_word(%{merged_at: %DateTime{}}, _s), do: "Merged"
  defp worker_word(%{stopped_at: %DateTime{}}, _s), do: "Stopped"
  defp worker_word(%{status: status}, _s) when status != :started, do: "Did not start"
  defp worker_word(_w, s), do: ended(s)

  ### Threads

  defp started_threads(key, wall) do
    threads_with_domain() |> where(^opened_from(key)) |> of_domain(:thread, wall)
  end

  defp opened_from("thread:" <> id = key),
    do: dynamic([thread: t], t.parent_thread_id == ^id or t.opener == ^key)

  defp opened_from(key), do: dynamic([thread: t], t.opener == ^key)

  # The domain as Ontic.Threads.domain/3 has it.
  defp threads_with_domain do
    domains =
      from t in Thread,
        left_join: p in Project,
        on: p.id == t.project_id,
        left_join: d in ProfileDomain,
        on: d.harness == t.harness and d.profile == t.profile,
        select: %{
          id: t.id,
          domain:
            type(
              fragment(
                "CASE WHEN ? IS NOT NULL THEN ? ELSE coalesce(?, 'work') END",
                t.project_id,
                p.domain,
                own_domain(t, d)
              ),
              p.domain
            )
        }

    from(t in Thread, as: :thread, join: d in subquery(domains), as: :domain, on: d.id == t.id)
  end

  defp threads(key, wall) do
    from [thread: t] in started_threads(key, wall),
      where: not is_nil(t.settled_at) or not is_nil(t.archived_at),
      order_by: [desc: coalesce(t.settled_at, t.archived_at)],
      select: %{row: t, total: over(count(t.id))}
  end

  defp snoozed(key, wall) do
    now = DateTime.utc_now()

    from([thread: t] in started_threads(key, wall),
      where: is_nil(t.settled_at) and is_nil(t.archived_at) and t.snoozed_until > ^now,
      order_by: [asc: t.inserted_at]
    )
    |> Repo.all()
    |> Enum.map(&%{thread(&1) | presence: :snoozed, outcome: nil, at: nil})
  end

  defp thread(%Thread{} = t) do
    %{
      blank("thread:" <> t.id, :thread, Thread.display_title(t.title) || "New thread")
      | harness: t.harness,
        model: Models.with_effort(t.model, t.effort),
        outcome: if(t.settled_at, do: "Settled", else: "Archived"),
        at: t.settled_at || t.archived_at,
        path: "/chat/" <> t.id
    }
  end

  ### Helpers and flows

  # A flow's steps are helpers too, and stand under their flow.
  defp helpers(key, wall) do
    steps = from st in Step, where: not is_nil(st.session_id), select: st.session_id

    from(h in Session,
      as: :domain,
      where: h.kind == :helper and h.parent_session_id in subquery(askers(key, wall)),
      where: h.status in [:idle, :ended] and h.id not in subquery(steps),
      order_by: [desc: coalesce(h.ended_at, h.updated_at)],
      select: %{row: h, total: over(count(h.id))}
    )
    |> of_domain(:session, wall)
  end

  defp helper(%Session{} = h) do
    %{
      blank("helper:" <> h.id, :helper, Helpers.title(h) || Helpers.label(h))
      | harness: h.harness,
        model: Models.with_effort(h.model, h.effort),
        outcome: if(h.status == :ended, do: ended(h), else: "Answered"),
        at: h.ended_at || h.updated_at,
        path: Helpers.thread_path(h.id)
    }
  end

  defp flows(key, wall) do
    from [domain: r] in started_flows(key, wall),
      where: r.status not in ^Run.active_statuses(),
      order_by: [desc: coalesce(r.finished_at, r.updated_at)],
      select: %{row: r, total: over(count(r.id))}
  end

  # The one that leads a project hears of every flow that runs in it, whoever started it.
  defp running_flows(key, wall) do
    from(r in Run,
      as: :domain,
      where: r.status in ^Run.active_statuses(),
      where:
        r.parent_session_id in subquery(askers(key, wall)) or r.project_id in subquery(led(key)),
      order_by: [asc: r.inserted_at]
    )
    |> of_domain(:flow, wall)
    |> Repo.all()
    |> with_phases()
  end

  # The projects that conversation leads, as `Ontic.Projects.Lead.chat/2` has it.
  defp led(key) do
    projects =
      from p in Project,
        left_join: t in Thread,
        on: t.id == p.lead_thread_id and t.project_id == p.id and is_nil(t.archived_at),
        select: p.id

    case key do
      "thread:" <> id -> from [p, t] in projects, where: t.id == ^id
      "chat:" <> id -> from [p, t] in projects, where: p.lead_agent_id == ^id and is_nil(t.id)
      _worker_or_helper -> from p in projects, where: false
    end
  end

  # A flow with the steps of each stage, which run together.
  defp with_phases([]), do: []

  defp with_phases(runs) do
    runs = Repo.preload(runs, :steps)
    ids = for run <- runs, %{session_id: "" <> _ = id} <- run.steps, do: id

    sessions =
      from(s in Session, where: one_of(s.id, ^ids), select: {s.id, s}) |> Repo.all() |> Map.new()

    for run <- runs do
      phases =
        run.steps
        |> Enum.group_by(& &1.stage_index)
        |> Enum.sort()
        |> Enum.map(fn {index, steps} ->
          members =
            steps
            |> Enum.sort_by(&{unix(&1.inserted_at), &1.name})
            |> Enum.map(&step(&1, sessions))

          %{name: "Stage #{index + 1}", state: phase_state(steps), members: members}
        end)

      Map.merge(flow(run), %{mode: run.mode, phases: phases})
    end
  end

  defp phase_state(steps) do
    states = for step <- steps, do: step.status

    Enum.find([:running, :failed, :cancelled], &(&1 in states)) ||
      cond do
        Enum.all?(states, &(&1 == :completed)) -> :completed
        :completed in states -> :running
        true -> :pending
      end
  end

  defp step(%Step{} = st, sessions) do
    session = sessions[st.session_id]
    over? = st.status in [:completed, :failed, :cancelled]
    key = if session, do: "helper:" <> session.id, else: "step:" <> st.id

    %{
      blank(key, :helper, st.name)
      | harness: session && session.harness,
        model: session && Models.with_effort(session.model, session.effort),
        presence: step_presence(st.status, session),
        since: if(st.status == :running, do: st.started_at),
        outcome: if(over?, do: st.status |> to_string() |> String.capitalize()),
        at: if(over?, do: st.finished_at || st.updated_at),
        path: session && Helpers.thread_path(session.id)
    }
  end

  defp step_presence(:pending, _session), do: :queued
  defp step_presence(:running, %Session{} = session), do: Presence.of(session)
  defp step_presence(:running, _none), do: :working
  defp step_presence(_over, _session), do: nil

  defp started_flows(key, wall) do
    from(r in Run, as: :domain, where: r.parent_session_id in subquery(askers(key, wall)))
    |> of_domain(:flow, wall)
  end

  # A flow has no page of its own to open.
  defp flow(%Run{} = r) do
    over? = r.status not in Run.active_statuses()

    %{
      blank("flow:" <> r.id, :flow, r.title || "Flow")
      | presence: if(!over?, do: if(r.status == :queued, do: :queued, else: :working)),
        since: r.started_at || r.inserted_at,
        outcome: if(over?, do: r.status |> to_string() |> String.capitalize()),
        at: if(over?, do: r.finished_at || r.updated_at)
    }
  end

  defp ended(nil), do: "Finished"
  defp ended(%{end_reason: :ended_by_owner}), do: "Stopped"

  defp ended(%{end_reason: reason}) do
    case Presence.why(reason) do
      nil -> "Finished"
      why -> String.capitalize(why)
    end
  end

  ### Who started it

  # The key of the conversation it came from, with the starter's name where only that is known.
  defp starter("thread:" <> id) do
    case Repo.get(Thread, id) do
      nil -> nil
      thread -> {Starter.opened_from(thread), thread.starter_name}
    end
  end

  defp starter("worker:" <> ref) do
    case Repo.get_by(Worker, ticket_ref: ref) do
      %{started_by_session_id: id} when is_binary(id) -> {Starter.key(id), nil}
      %{started_by_remote: %{"peer" => _} = by} -> {nil, by["agent"]}
      _nobody -> nil
    end
  end

  defp starter("helper:" <> id) do
    case Repo.get(Session, id) do
      %{parent_session_id: parent} when is_binary(parent) -> {asker(parent), nil}
      _none -> nil
    end
  end

  defp starter(_chat), do: nil

  defp asker(id) do
    case Repo.get(Session, id) do
      %{kind: :helper} -> "helper:" <> id
      nil -> nil
      _session -> Starter.key(id)
    end
  end

  defp known(nil, _wall), do: nil

  defp known({key, name}, wall) do
    found(key, wall) || if(name && not elem(wall, 1), do: blank("starter:#{key}", :chat, name))
  end

  defp found("thread:" <> id, wall) do
    found = from [thread: t] in threads_with_domain(), where: t.id == ^id
    row = found |> of_domain(:thread, wall) |> Repo.one()
    row && starter_of(thread(row))
  end

  defp found("worker:" <> ref, wall) do
    found =
      from [worker: w, session: s] in any_worker(), where: w.ticket_ref == ^ref, select: {w, s}

    row = found |> of_domain(:worker, wall) |> Repo.one()

    row && starter_of(worker(row))
  end

  defp found("helper:" <> id, wall) do
    row =
      Repo.one(from(h in Session, as: :domain, where: h.id == ^id) |> of_domain(:session, wall))

    row && starter_of(helper(row))
  end

  # An agent's own chat has no domain of its own, so no link hears of it here. The rows of
  # its machine say whose it is.
  defp found("chat:" <> id, {_only, false}) do
    with %Agent{} = agent <- Repo.get(Agent, id),
         do: %{blank("chat:" <> id, :chat, agent.name) | path: "/chat/" <> agent.slug}
  end

  defp found(_elsewhere, _wall), do: nil

  # Of the one that started this it says what it is, not how it ended.
  defp starter_of(member), do: %{member | outcome: nil, at: nil}
end
