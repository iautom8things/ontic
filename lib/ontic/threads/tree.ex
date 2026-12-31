defmodule Ontic.Threads.Tree do
  @moduledoc """
  What stands under what (ontic.runtime.session.req.thread_tree): the row each thread and
  worker belongs under, and how much works and was finished below it.

  A thread belongs under the conversation it was started from (`Ontic.Threads.Starter`), a
  worker under the one that started it. A conversation with no row, since it is settled,
  snoozed, archived or gone, hands what is under it to the one above it. A thread an agent
  started that finds no row this way belongs under the conversation that leads its project
  (`Ontic.Projects.Lead.chat/2`), worked out here and never stored. Without that it has a
  row of its own. A lead always has its own.

  Work below a row counts for every row above it. Active is a thread, a worker or a helper
  that works or waits on the owner. Done is a child thread at the earlier of settled and
  archived, a worker once its pull request merged, else when its session finished, and a
  helper whose session finished. A stopped or dismissed one is not done. Each counts once, on
  the machine it ran on, an archived child too. What was done in the last 24 hours is kept in
  eight parts of three hours, the oldest first.

  The counts are kept by domain, since a linked machine learns only of the domains it may see.
  One read serves every row. It walks in memory and never visits a row twice, so a loop ends.
  """
  import Ecto.Query, only: [from: 2]
  import Ontic.Threads.Thread, only: [own_domain: 2]
  import Ontic.Compat.LegacyOwner, only: [by_owner?: 1]
  import Ontic.Repo.Dialect, only: [json_text: 2]

  alias Ontic.Agents.{Agent, Presence}
  alias Ontic.Domains.ProfileDomain
  alias Ontic.Fleet.Starters
  alias Ontic.Projects.Project
  alias Ontic.Repo
  alias Ontic.Runtime.Inbox
  alias Ontic.Runtime.Inbox.Row
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread
  alias Ontic.Workers.Worker

  @type counts :: %{
          active: non_neg_integer(),
          day: [non_neg_integer()],
          week: non_neg_integer()
        }

  @typedoc """
  One row: the key of its parent, that one's domain, the lead of its project, what its thread
  keeps of who started it (on an agent's own chat only when the owner last wrote, on a worker
  the `starter_name`, `starter`, the key of the conversation that started it, and
  `started_there`, that one on another machine as `Ontic.Fleet.Starters.among/1` takes it)
  and the counts below it by domain. `moved` is where a conversation between it and its parent went on,
  as `moved_to/1` names it.
  """
  @type node_info :: %{
          parent: Presence.key() | nil,
          parent_domain: atom(),
          lead: Presence.key() | nil,
          moved: String.t() | nil,
          thread: map(),
          below: %{atom() => counts()}
        }

  @parts 8
  @part_seconds 3 * 60 * 60
  @none %{active: 0, day: List.duplicate(0, @parts), week: 0}
  @finished [:finished, :idle]
  @busy [:working, :waiting]
  @unstarted %{
    started_by: nil,
    starter_name: nil,
    parent_id: nil,
    opener: nil,
    away: nil,
    owner_last_wrote_at: nil
  }

  @doc """
  The tree of `rows`, by key. A row has `:key`, `:presence`, `:helpers` and
  `:delegated_workers` as `Ontic.Agents.Presence.threads/1` gives them.
  """
  @spec read([map()], DateTime.t()) :: %{Presence.key() => node_info()}
  def read(rows, now \\ DateTime.utc_now()) do
    day = DateTime.add(now, -24, :hour)
    week = DateTime.add(now, -7 * 24, :hour)

    chats = for %{key: {:chat, id}} <- rows, do: id
    shown = for %{key: {:worker, ref}} <- rows, do: ref

    {threads, helpers, workers, wrote} =
      Repo.read_many([
        &threads/0,
        fn -> helpers(day, week) end,
        fn -> workers(week, shown) end,
        fn -> wrote(chats) end
      ])

    refs =
      for({{:worker, ref}, _domain, _day, _week} <- helpers, do: ref) ++
        for {_id, %{opener: "worker:" <> ref}} <- threads, do: ref

    workers = with_starters(workers, refs)
    rows = Map.new(rows, &{&1.key, &1})
    tree = %{threads: threads, workers: workers, wrote: wrote, rows: rows}

    items =
      Enum.flat_map(Map.values(rows), &live(&1)) ++
        for({key, domain, d, w} <- helpers, do: {key, domain, %{@none | day: d, week: w}}) ++
        Enum.flat_map(workers, &worker(&1, rows, day, week)) ++
        Enum.flat_map(threads, &thread(&1, tree, day, week))

    # Every row that anything hangs under walks up once.
    lines =
      for key <- Enum.uniq(Map.keys(rows) ++ Enum.map(items, &bare(elem(&1, 0)))),
          into: %{},
          do: {key, above(key, tree)}

    below = Enum.reduce(items, %{}, &count(&1, &2, lines, tree))

    for {key, _row} <- rows, into: %{} do
      parent = List.first(lines[key])

      {key,
       %{
         parent: parent,
         parent_domain: domain(parent, tree),
         lead: lead_of(key, tree),
         moved: moved(key, tree),
         thread: thread_of(key, tree),
         below: Map.get(below, key, %{})
       }}
    end
  end

  @doc "The counts below a row, of the domains `seen?` allows."
  @spec counts(node_info(), (atom() -> boolean())) :: counts()
  def counts(%{below: below}, seen?) do
    for {domain, counts} <- below, seen?.(domain), reduce: @none do
      sum -> add(sum, counts)
    end
  end

  @doc """
  Whether a reply there is for the owner: they or a routine of theirs started it, or they
  wrote in it. What agents write to each other asks nothing of them.
  """
  @spec theirs?(node_info()) :: boolean()
  def theirs?(%{thread: thread}),
    do: thread.started_by in [:owner, :routine] or thread.owner_last_wrote_at != nil

  @doc "A row's key as a thread keeps it: `thread:<id>`, `chat:<agent id>` or `worker:<ref>`."
  @spec key(Presence.key() | nil) :: String.t() | nil
  def key(nil), do: nil
  def key({kind, id}), do: "#{kind}:#{id}"

  @doc "The key a thread goes on under on another machine, `<machine>:thread:<id>`, or nil."
  @spec moved_to(map() | nil) :: String.t() | nil
  def moved_to(%{"state" => "gone", "instance" => machine, "slug" => id}),
    do: "#{machine}:thread:#{id}"

  def moved_to(_here), do: nil

  # What stands between a row and its parent has no row. One of them may have moved.
  defp moved(key, tree) do
    key
    |> walk(tree, [])
    |> Enum.take_while(&(not open?(&1, tree)))
    |> Enum.find_value(fn
      {:thread, id} -> moved_to(tree.threads[id].away)
      _other -> nil
    end)
  end

  defp lead_of({:thread, id}, tree) do
    with %{} = thread <- tree.threads[id], do: lead(thread, tree)
  end

  defp lead_of(_other, _tree), do: nil

  defp bare({:above, key}), do: key
  defp bare(key), do: key

  defp add(a, b) do
    %{active: a.active + b.active, day: Enum.zip_with(a.day, b.day, &+/2), week: a.week + b.week}
  end

  defp count({key, domain, counts}, below, lines, tree) do
    own = if open?(key, tree), do: [key], else: []

    Enum.reduce(own ++ lines[bare(key)], below, fn key, below ->
      Map.update(below, key, %{domain => counts}, fn domains ->
        Map.update(domains, domain, counts, &add(&1, counts))
      end)
    end)
  end

  ## What counts, as {what it hangs under, its domain, its counts}. A thread counts above
  ## itself, wherever that is.

  # Live helpers, and the workers a thread started on another machine.
  defp live(row) do
    helpers =
      for helper <- row[:helpers] || [],
          helper.presence in @busy or helper.answering,
          do: {row.key, helper.domain, %{@none | active: 1}}

    away =
      for worker <- row[:delegated_workers] || [],
          worker.remote_peer != nil and worker.presence in @busy,
          do: {row.key, nil, %{@none | active: 1}}

    helpers ++ away
  end

  defp worker({ref, worker}, rows, day, week) do
    busy? =
      worker.status in [:queued, :starting] or
        match?(%{presence: p} when p in @busy, rows[{:worker, ref}])

    cond do
      worker.starter == nil -> []
      busy? -> [{worker.starter, worker.domain, %{@none | active: 1}}]
      true -> done(worker.starter, worker.domain, worker.done_at, day, week)
    end
  end

  defp thread({id, thread}, tree, day, week) do
    if match?(%{presence: p} when p in @busy, tree.rows[{:thread, id}]),
      do: [{{:above, {:thread, id}}, thread.domain, %{@none | active: 1}}],
      else:
        done(
          {:above, {:thread, id}},
          thread.domain,
          earlier(thread.settled_at, thread.archived_at),
          day,
          week
        )
  end

  defp earlier(nil, at), do: at
  defp earlier(at, nil), do: at
  defp earlier(a, b), do: Enum.min([a, b], DateTime)

  defp done(_key, _domain, nil, _day, _week), do: []

  defp done(key, domain, at, day, week) do
    cond do
      DateTime.compare(at, day) != :lt -> [{key, domain, %{@none | day: part(at, day), week: 1}}]
      DateTime.compare(at, week) != :lt -> [{key, domain, %{@none | week: 1}}]
      true -> []
    end
  end

  # One, in the three hours it was done in. A clock that was set back leaves it in the last.
  defp part(at, day) do
    nth = at |> DateTime.diff(day) |> div(@part_seconds) |> min(@parts - 1)
    List.replace_at(@none.day, nth, 1)
  end

  ## Upwards

  # The rows above `key`, nearest first. What an agent started falls to the lead when
  # nothing it came from has a row. A lead stands under nothing, so this makes no loop.
  defp above(key, tree) do
    with [] <- key |> walk(tree, []) |> Enum.filter(&open?(&1, tree)),
         {:thread, id} <- key,
         %{started_by: :agent} = thread <- tree.threads[id],
         lead when lead not in [nil, key] <- lead(thread, tree),
         true <- open?(lead, tree) do
      [lead]
    else
      [_ | _] = rows -> rows
      _none -> []
    end
  end

  defp walk(key, tree, path) do
    case parent(List.first(path) || key, tree) do
      nil ->
        Enum.reverse(path)

      ^key ->
        []

      next ->
        if next in path, do: until(Enum.reverse(path), next), else: walk(key, tree, [next | path])
    end
  end

  # A loop further up ends at its first row.
  defp until(path, key), do: Enum.take_while(path, &(&1 != key)) ++ [key]

  defp parent({:worker, ref}, tree) do
    with %{starter: starter} <- tree.workers[ref], do: starter
  end

  defp parent({:thread, id}, tree) do
    thread = tree.threads[id]

    cond do
      thread == nil or lead(thread, tree) == {:thread, id} -> nil
      source = source(thread, tree) -> source
      thread.started_by == :agent -> lead(thread, tree)
      true -> nil
    end
  end

  defp parent(_chat, _tree), do: nil

  # The conversation it was started from, where this machine knows it.
  defp source(%{parent_id: id}, tree) when is_map_key(tree.threads, id), do: {:thread, id}

  defp source(%{opener: "worker:" <> ref}, tree) when is_map_key(tree.workers, ref),
    do: {:worker, ref}

  defp source(%{opener: "chat:" <> id}, tree) when is_map_key(tree.rows, {:chat, id}),
    do: {:chat, id}

  defp source(_thread, _tree), do: nil

  # As Ontic.Projects.Lead.chat/2 has it.
  defp lead(%{project_id: nil}, _tree), do: nil

  defp lead(%{project_id: project, lead_id: id, lead_agent_id: agent}, tree) do
    case tree.threads[id] do
      %{project_id: ^project, archived_at: nil} -> {:thread, id}
      _none -> if agent && not plain?(tree.rows[{:chat, agent}]), do: {:chat, agent}
    end
  end

  # The plain chat agent has no chat of its own that could lead.
  defp plain?(row), do: row == nil or row.slug == Ontic.Threads.plain_slug()

  defp open?(key, tree), do: is_map_key(tree.rows, key)

  defp domain({:thread, id}, tree), do: tree.threads[id].domain
  defp domain({:worker, ref}, tree), do: tree.workers[ref] && tree.workers[ref].domain
  defp domain(_chat, _tree), do: nil

  # What an agent's thread or a worker really came from, never the lead it falls to.
  defp thread_of({:thread, id}, tree) do
    case tree.threads[id] do
      nil -> @unstarted
      thread -> Map.put(thread, :source, key(source(thread, tree)))
    end
  end

  defp thread_of({:chat, id}, tree), do: %{@unstarted | owner_last_wrote_at: tree.wrote[id]}

  defp thread_of({:worker, ref}, tree) do
    case tree.workers[ref] do
      nil ->
        @unstarted

      worker ->
        @unstarted
        |> Map.merge(Map.take(worker, [:starter, :starter_name, :started_there]))
        |> Map.put(:source, key(worker.starter))
    end
  end

  ## Reads

  # The open threads, and the archived ones that can stand between others.
  defp threads do
    Repo.all(
      from t in Thread,
        left_join: p in Project,
        on: p.id == t.project_id,
        left_join: d in ProfileDomain,
        on: d.harness == t.harness and d.profile == t.profile,
        where:
          is_nil(t.archived_at) or t.started_by == :agent or not is_nil(t.parent_thread_id) or
            not is_nil(t.opener),
        select:
          {t.id,
           %{
             project_id: t.project_id,
             parent_id: t.parent_thread_id,
             opener: t.opener,
             away: t.away,
             lead_id: p.lead_thread_id,
             lead_agent_id: p.lead_agent_id,
             started_by: t.started_by,
             starter_name: t.starter_name,
             owner_last_wrote_at: t.owner_last_wrote_at,
             settled_at: t.settled_at,
             archived_at: t.archived_at,
             project_domain: p.domain,
             profile_domain: own_domain(t, d)
           }}
    )
    |> Map.new(fn {id, t} ->
      # As Ontic.Threads.domain/3 has it.
      domain = if t.project_id, do: t.project_domain, else: t.profile_domain || :work
      {id, Map.put(t, :domain, domain)}
    end)
  end

  # When the owner last wrote in each agent's own chat. Its agent keeps no such time, since
  # a change of an agent is history.
  defp wrote(agent_ids) do
    Repo.all(
      from r in Row,
        join: s in Session,
        on: s.id == r.session_id,
        where: s.kind == :chat and is_nil(s.thread_id) and s.agent_id in ^agent_ids,
        where: by_owner?(r.by) and is_nil(json_text(r.attachments, "starter")),
        group_by: s.agent_id,
        select: {s.agent_id, max(r.inserted_at)}
    )
    |> Map.new()
  end

  defp helpers(day, week) do
    query =
      from h in Session,
        join: s in Session,
        on: s.id == coalesce(h.root_session_id, h.parent_session_id),
        where: h.kind == :helper and h.status == :ended and h.end_reason in ^@finished,
        where: h.ended_at >= ^week,
        group_by: [s.kind, s.agent_id, s.ticket_ref, s.thread_id, h.domain],
        select: %{
          kind: s.kind,
          agent_id: s.agent_id,
          ticket_ref: s.ticket_ref,
          thread_id: s.thread_id,
          domain: h.domain,
          week: count(h.id)
        }

    # How many ended since the start of each part. The difference to the next is the part's own.
    query =
      Enum.reduce(0..(@parts - 1), query, fn nth, query ->
        since = DateTime.add(day, nth * @part_seconds)
        from h in query, select_merge: %{^nth => filter(count(h.id), h.ended_at >= ^since)}
      end)

    for row <- Repo.all(query) do
      since = for nth <- 0..(@parts - 1), do: row[nth]
      {Presence.key(row), row.domain, Enum.zip_with(since, tl(since) ++ [0], &-/2), row.week}
    end
  end

  # The workers that have a row, run or wait to, and those done in the last week.
  defp workers(week, shown) do
    from([w, own] in workers_query(),
      where:
        w.ticket_ref in ^shown or w.status in [:queued, :starting] or w.merged_at >= ^week or
          (is_nil(w.stopped_at) and own.status != :ended) or own.ended_at >= ^week
    )
    |> read_workers()
  end

  # Work can hang under a worker that is long done. Its line up goes through it.
  defp with_starters(workers, refs) do
    starters = for {_ref, %{starter: {:worker, ref}}} <- workers, do: ref

    case Enum.uniq(refs ++ starters) -- Map.keys(workers) do
      [] ->
        workers

      missing ->
        case read_workers(from w in workers_query(), where: w.ticket_ref in ^missing) do
          found when found == %{} -> workers
          found -> with_starters(Map.merge(workers, found), [])
        end
    end
  end

  defp workers_query do
    from w in Worker,
      left_join: own in Session,
      on: own.id == w.session_id,
      left_join: p in Project,
      on: p.id == w.project_id,
      left_join: s in Session,
      on: s.id == w.started_by_session_id,
      left_join: r in Session,
      on: r.id == coalesce(s.root_session_id, s.parent_session_id) and s.kind == :helper,
      left_join: by in Session,
      on: by.id == coalesce(r.id, s.id),
      left_join: t in Thread,
      on: t.id == by.thread_id,
      left_join: a in Agent,
      on: a.id == by.agent_id,
      left_join: bw in Worker,
      on: by.kind == :worker and bw.ticket_ref == by.ticket_ref,
      select:
        {w.ticket_ref,
         %{
           status: w.status,
           domain: coalesce(p.domain, w.domain),
           merged_at: w.merged_at,
           live: own.status != :ended,
           end_reason: own.end_reason,
           ended_at: own.ended_at,
           starter: map(by, [:id, :kind, :agent_id, :ticket_ref, :thread_id]),
           title: coalesce(bw.title, t.title),
           agent_name: a.name,
           away: w.started_by_remote
         }}
  end

  defp read_workers(query) do
    for {ref, w} <- Repo.all(query), into: %{} do
      starter = if w.starter && w.starter.id, do: w.starter

      {ref,
       %{
         status: w.status,
         domain: domain_atom(w.domain),
         starter: starter && Presence.key(starter),
         starter_name: starter_name(starter, w),
         started_there: unless(starter, do: started_there(w.away)),
         done_at: unless(w.live, do: w.merged_at || if(w.end_reason in @finished, do: w.ended_at))
       }}
    end
  end

  defp started_there(%{"peer" => machine} = by) do
    %{
      machine: machine,
      conversation: Starters.cast(by["conversation"]),
      session: by["session_id"]
    }
  end

  defp started_there(_none), do: nil

  # What the conversation that started a worker is called now, or the agent on another machine
  # as its start named it. Nil for one the owner started.
  defp starter_name(nil, %{away: %{"agent" => name}}), do: Inbox.shown_name(name)
  defp starter_name(nil, _worker), do: nil

  defp starter_name(%{kind: :worker, ticket_ref: ref}, w),
    do: Inbox.chat_name(w.title || ref, w.agent_name)

  defp starter_name(_chat, w), do: Inbox.chat_name(w.title, w.agent_name)

  defp domain_atom(domain) when is_atom(domain), do: domain
  defp domain_atom(domain) when domain in ~w(work personal), do: String.to_existing_atom(domain)
end
