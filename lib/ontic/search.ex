defmodule Ontic.Search do
  @moduledoc "Searches the places and records named in the command palette."
  import Ecto.Query

  alias Ontic.{Repo, Repos}
  alias Ontic.Agents.Agent
  alias Ontic.Bw.Store
  alias Ontic.Projects.Project
  alias Ontic.Sessions.Session
  alias Ontic.Workers.Worker

  @db Application.compile_env(:ontic, :db, :postgres)

  @empty %{
    threads: [],
    projects: [],
    repos: [],
    agents: [],
    facts: [],
    sessions: [],
    tickets: [],
    ticket_errors: [],
    fleet: %{threads: [], workers: [], projects: []}
  }

  @groups [:threads, :projects, :agents, :facts, :sessions, :tickets, :fleet]

  @doc """
  Returns matches by kind, up to :limit in each group. `:only` names the
  groups to read (all of them by default), so the palette runs each group
  as its own task and shows it as it lands.

  `:threads` holds chat agents, then open threads, project, plain and
  standalone alike (on their title, a word of their description, their
  agent's name and their project's name, each as `%{thread:, agent:, project:}` with `project`
  nil outside a project; a thread bound to a worktree also
  matches on its branch), then workers (on title, ticket ref and their
  worktree's folder name, ontic.worktrees.search). Worktrees match from
  their rows in Postgres, never from disk. `:projects` match on name,
  slug, repo key, working folder name and description; a pinned project outranks an
  unpinned one that matches as well. `:repos`
  holds the local repos no project tracks yet, from the catalog snapshot.
  `:fleet` holds the agents, workers and projects of the owner's other
  machines that match, initially 5 of each, from their last snapshots in
  memory (`Ontic.Fleet.Remote.search/2`), so it sends nothing over the
  network.

  Threads and workers match through the expression indexes of
  20261211140000_search_indexes, and facts through the union of the
  facts, nodes and fact_sources text indexes, so no group reads a whole
  table (ontic.web.shell.req.palette_streaming). A SQLite build answers the
  same through `Ontic.Search.Sqlite`.
  """
  def search(query, opts \\ []) do
    case String.trim(query) do
      "" ->
        @empty

      text ->
        limit = Keyword.get(opts, :limit, 12)

        fleet_limit = Keyword.get(opts, :fleet_limit, Keyword.get(opts, :limit, 5))

        opts
        |> Keyword.get(:only, @groups)
        |> Enum.reduce(@empty, fn key, acc ->
          count = if key == :fleet, do: fleet_limit, else: limit
          Map.merge(acc, group(key, text, count))
        end)
    end
  end

  @doc """
  How well `name` answers `query`, best first: 0 the name itself, 1 its
  start, 2 the start of a word, 3 inside a word, 4 found by other text or a
  near spelling.
  """
  @spec rank(String.t() | nil, String.t()) :: 0..4
  def rank(nil, _query), do: 4

  def rank(name, query) do
    name = name |> String.trim() |> String.downcase()
    query = query |> String.trim() |> String.downcase()

    cond do
      name == query -> 0
      String.starts_with?(name, query) -> 1
      String.contains?(name, " " <> query) -> 2
      String.contains?(name, query) -> 3
      true -> 4
    end
  end

  @doc "When each thread and each agent's own chat was last used, by its id."
  @spec used_at([Ecto.UUID.t()], [Ecto.UUID.t()]) :: %{Ecto.UUID.t() => DateTime.t()}
  def used_at(thread_ids, agent_ids) do
    threads =
      from s in Session,
        where: s.thread_id in ^thread_ids,
        group_by: s.thread_id,
        select: {s.thread_id, max(s.inserted_at), max(s.last_visit_at)}

    chats =
      from s in Session,
        where: s.agent_id in ^agent_ids and is_nil(s.thread_id),
        group_by: s.agent_id,
        select: {s.agent_id, max(s.inserted_at), max(s.last_visit_at)}

    for {id, started, visited} <- Repo.all(threads) ++ Repo.all(chats), into: %{} do
      {id, Enum.max([started, visited || started], DateTime)}
    end
  end

  @doc "Whether something last used at `at` is a day old or more."
  @spec old?(DateTime.t() | nil) :: boolean()
  def old?(at), do: is_nil(at) or DateTime.diff(DateTime.utc_now(), at, :hour) >= 24

  @doc "The ids of the `workers` that ended a day ago or more. One with a session still open has not ended."
  @spec old_workers([Worker.t()]) :: MapSet.t(Ecto.UUID.t())
  def old_workers([]), do: MapSet.new()

  def old_workers(workers) do
    refs = Enum.map(workers, & &1.ticket_ref)

    sessions =
      from(s in Session,
        where: s.kind == :worker and s.ticket_ref in ^refs,
        group_by: [s.ticket_ref, s.status],
        select: {s.ticket_ref, s.status, max(s.ended_at)}
      )
      |> Repo.all()
      |> Enum.group_by(&elem(&1, 0))

    for w <- workers,
        w.status not in [:queued, :starting],
        own = Map.get(sessions, w.ticket_ref, []),
        Enum.all?(own, fn {_ref, status, _at} -> status == :ended end),
        ends =
          [w.stopped_at, w.merged_at, w.started_at || w.inserted_at] ++
            Enum.map(own, &elem(&1, 2)),
        ends |> Enum.reject(&is_nil/1) |> Enum.max(DateTime) |> old?(),
        into: MapSet.new(),
        do: w.id
  end

  defp group(:threads, text, limit) do
    agents = chat_agents(text, limit)
    project_threads = project_threads(text, limit)
    %{threads: Enum.take(agents ++ project_threads ++ workers(text, limit), limit)}
  end

  defp group(:agents, text, limit), do: %{agents: chat_agents(text, limit)}

  defp group(:projects, text, limit),
    do: %{projects: projects(text, limit), repos: repo_matches(text, limit)}

  defp group(:facts, text, limit), do: %{facts: facts(text, limit)}
  defp group(:sessions, text, limit), do: %{sessions: sessions(text, limit)}

  defp group(:tickets, text, limit) do
    {tickets, errors} = ticket_matches(text, limit)
    %{tickets: tickets, ticket_errors: errors}
  end

  defp group(:fleet, text, limit), do: %{fleet: Ontic.Fleet.Remote.search(text, limit)}

  if @db == :sqlite do
    alias Ontic.Search.Sqlite

    defp chat_agents(text, limit),
      do: Sqlite.named(from(a in Agent, where: a.kind == :chat), :agents, text, limit)

    defp projects(text, limit) do
      order = [desc: :rail_pinned, desc: :inserted_at]
      Sqlite.named(Project, :projects, text, limit, order)
    end

    defp project_threads(text, limit) do
      agent_ids = text |> name_matches(Agent) |> Enum.map(& &1.id)
      project_ids = text |> projects(100) |> Enum.map(& &1.id)
      Sqlite.threads(text, limit, agent_ids, project_ids)
    end

    defp workers(text, limit), do: Sqlite.workers(text, limit)
    defp name_matches(text, Agent), do: Sqlite.named(Agent, :agents, text, 100)
    defp project_facts(text, limit), do: Sqlite.project_facts(text, limit)
  else
    alias Ontic.Ontology

    defmacrop label(bindings, name, alias_name) do
      quote do
        dynamic(
          unquote(bindings),
          fragment("concat_ws(' ', ?, ?)", unquote(name), unquote(alias_name))
        )
      end
    end

    defp chat_agents(text, limit) do
      agents = from a in Agent, where: a.kind == :chat
      ranked(agents, label([a], a.name, a.slug), text, limit)
    end

    defp projects(text, limit) do
      ranked(
        Project,
        dynamic(
          [p],
          fragment(
            "concat_ws(' ', ?, ?, ?, substring(rtrim(?, '/') from '[^/]*$'), ?)",
            p.name,
            p.slug,
            p.repo_key,
            p.workdir,
            p.description
          )
        ),
        text,
        limit,
        desc: :rail_pinned,
        desc: :inserted_at
      )
    end

    # The two expressions match the indexes of 20261211140000_search_indexes
    # character for character, or Postgres reads the whole table.
    defmacrop thread_text(t) do
      quote do
        fragment(
          "lower(coalesce(?, '') || ' ' || coalesce(?, ''))",
          unquote(t).title,
          unquote(t).worktree_branch
        )
      end
    end

    defmacrop worker_text(w) do
      quote do
        fragment(
          "lower(coalesce(?, '') || ' ' || coalesce(?, '') || ' ' || coalesce(substring(rtrim(?, '/') from '[^/]*$'), ''))",
          unquote(w).title,
          unquote(w).ticket_ref,
          unquote(w).worktree
        )
      end
    end

    # A thread matches on its own title or branch, or through its PM or its
    # project, which are few enough to match first. Plain and standalone
    # threads have no project, so every title the rail shows is found.
    defp project_threads(text, limit) do
      key = String.downcase(text)
      like = like(key)
      agent_ids = text |> name_matches(Agent) |> Enum.map(& &1.id)
      project_ids = text |> projects(100) |> Enum.map(& &1.id)

      own =
        dynamic(
          [t],
          fragment("? <% ?", ^key, thread_text(t)) or like(thread_text(t), ^like) or
            fragment(
              "to_tsvector('simple', coalesce(?, '') || ' ' || coalesce(?, '')) @@ plainto_tsquery('simple', ?)",
              t.title,
              t.worktree_branch,
              ^text
            ) or
            fragment(
              "to_tsvector('simple', coalesce(?, '')) @@ plainto_tsquery('simple', ?)",
              t.description,
              ^text
            )
        )

      trigram(fn ->
        Repo.all(
          from t in Ontic.Threads.Thread,
            join: a in Agent,
            on: a.id == t.agent_id,
            left_join: p in Project,
            on: p.id == t.project_id,
            where: is_nil(t.archived_at),
            where:
              ^dynamic([t], ^own or t.agent_id in ^agent_ids or t.project_id in ^project_ids),
            order_by: [
              desc:
                fragment(
                  "word_similarity(?, lower(concat_ws(' ', ?, ?, ?, ?)))",
                  ^key,
                  t.title,
                  a.name,
                  p.name,
                  t.worktree_branch
                ),
              desc: t.inserted_at
            ],
            limit: ^limit,
            select: %{thread: t, agent: a, project: p}
        )
      end)
    end

    defp workers(text, limit) do
      key = String.downcase(text)

      trigram(fn ->
        Repo.all(
          from w in Worker,
            where:
              fragment("? <% ?", ^key, worker_text(w)) or like(worker_text(w), ^like(key)) or
                fragment(
                  "to_tsvector('simple', coalesce(?, '') || ' ' || coalesce(?, '')) @@ plainto_tsquery('simple', ?)",
                  w.title,
                  w.ticket_ref,
                  ^text
                ),
            order_by: [
              desc: fragment("word_similarity(?, ?)", ^key, worker_text(w)),
              desc: :inserted_at
            ],
            limit: ^limit
        )
      end)
    end

    # Agents of every kind and projects by name, the small tables a session
    # names through.
    defp name_matches(text, Agent), do: ranked(Agent, label([a], a.name, a.slug), text, 100)

    # The palette's facts: the ids that match by value, by a matching node
    # on either end, or by an excerpt they cite, unioned so each arm reads
    # its own index, then the standing facts among them.
    defp project_facts(text, limit) do
      key = Ontology.Node.normalize(text)
      like = like(key)

      nodes =
        from n in Ontology.Node,
          where: is_nil(n.retired_at) and is_nil(n.merged_into_id),
          where:
            fragment(
              "to_tsvector('simple', ontic_node_search_text(?, ?)) @@ plainto_tsquery('simple', ?)",
              n.name,
              n.alias_keys,
              ^text
            ) or fragment("? <% ?", ^key, n.name_key) or like(n.name_key, ^like),
          select: n.id

      by_value =
        from f in Ontology.Fact,
          where:
            fragment(
              "to_tsvector('simple', coalesce(?, '')) @@ plainto_tsquery('simple', ?)",
              f.value_text,
              ^text
            ) or fragment("? <% ?", ^key, f.value_text) or ilike(f.value_text, ^like),
          select: f.id

      by_subject = from f in Ontology.Fact, where: f.subject_id in subquery(nodes), select: f.id

      by_object =
        from f in Ontology.Fact, where: f.object_node_id in subquery(nodes), select: f.id

      by_excerpt =
        from fs in Ontology.FactSource,
          where:
            fragment(
              "to_tsvector('simple', coalesce(?, '')) @@ plainto_tsquery('simple', ?)",
              fs.excerpt,
              ^text
            ),
          select: fs.fact_id

      ids = by_value |> union(^by_subject) |> union(^by_object) |> union(^by_excerpt)

      trigram(fn ->
        Repo.all(
          from f in Ontology.Fact,
            where: f.id in subquery(ids),
            where: not is_nil(f.project_id) and f.status != :replaced and is_nil(f.retired_at),
            order_by: [
              desc: fragment("word_similarity(?, coalesce(?, ''))", ^key, f.value_text),
              desc: f.inserted_at
            ],
            limit: ^limit,
            preload: [:subject, :object_node]
        )
      end)
    end

    defp like(key), do: "%" <> String.replace(key, ~w(\\ % _), &("\\" <> &1)) <> "%"

    # `<%` reads pg_trgm.word_similarity_threshold, which only a transaction
    # can set for its own queries.
    defp trigram(fun) do
      {:ok, rows} =
        Repo.transaction(fn ->
          Repo.query!("SET LOCAL pg_trgm.word_similarity_threshold = 0.4")
          fun.()
        end)

      rows
    end

    defp ranked(query, label, text, limit, order \\ [desc: :inserted_at]) do
      key = String.downcase(text)

      match =
        dynamic(
          fragment("to_tsvector('simple', ?) @@ plainto_tsquery('simple', ?)", ^label, ^text) or
            fragment("? <% lower(?)", ^key, ^label) or ilike(^label, ^like(key))
        )

      rank = dynamic(fragment("word_similarity(?, lower(?))", ^key, ^label))

      trigram(fn ->
        Repo.all(
          from row in query, where: ^match, order_by: ^[{:desc, rank} | order], limit: ^limit
        )
      end)
    end
  end

  # A session matches through its agent, its project or its worker, found
  # first, or by its ticket ref typed whole.
  defp sessions(text, limit) do
    agent_ids = text |> name_matches(Agent) |> Enum.map(& &1.id)
    project_ids = text |> projects(100) |> Enum.map(& &1.id)
    refs = text |> workers(100) |> Enum.map(& &1.ticket_ref)

    agent_ids |> session_query(project_ids, [text | refs], limit) |> Repo.all()
  end

  @doc false
  # Each arm reads an index: the agent and project ids theirs, the refs
  # sessions_ticket_ref_index on lower(ticket_ref).
  @spec session_query([Ecto.UUID.t()], [Ecto.UUID.t()], [String.t()], pos_integer()) ::
          Ecto.Query.t()
  def session_query(agent_ids, project_ids, refs, limit) do
    refs = Enum.map(refs, &String.downcase/1)

    from s in Session,
      left_join: a in Agent,
      on: a.id == s.agent_id,
      left_join: w in Worker,
      on: w.ticket_ref == s.ticket_ref,
      where:
        s.agent_id in ^agent_ids or s.project_id in ^project_ids or
          fragment("lower(?)", s.ticket_ref) in ^refs,
      order_by: [desc: s.inserted_at],
      limit: ^limit,
      select: %{session: s, agent: a, worker: w}
  end

  defp facts(text, limit) do
    facts = project_facts(text, limit)

    projects =
      Repo.all(from p in Project, where: p.id in ^Enum.map(facts, & &1.project_id))
      |> Map.new(&{&1.id, &1})

    for fact <- facts, project = projects[fact.project_id], do: {fact, project}
  end

  @doc """
  `text` cut into `{segment, hit?}` pairs where each word of `query` (two
  characters or more) shows, case aside, for the palette to mark. Never
  HTML: the template escapes each segment.
  """
  @spec snippet(String.t() | nil, String.t()) :: [{String.t(), boolean()}]
  def snippet(nil, _query), do: []

  def snippet(text, query) do
    words =
      query
      |> String.split()
      |> Enum.filter(&(String.length(&1) >= 2))
      |> Enum.sort_by(&(-String.length(&1)))
      |> Enum.map(&Regex.escape/1)

    case words do
      [] ->
        [{text, false}]

      words ->
        alternatives = Enum.join(words, "|")
        split = Regex.compile!("(#{alternatives})", "iu")
        whole = Regex.compile!("\\A(?:#{alternatives})\\z", "iu")

        split
        |> Regex.split(text, include_captures: true, trim: true)
        |> Enum.map(&{&1, Regex.match?(whole, &1)})
    end
  end

  if Mix.env() == :test do
    defp ticket_projection(labels?) do
      case Ontic.Env.async_owner() do
        nil ->
          if labels? do
            [
              {{{:"$1", :"$2"}, %{"search_text" => :"$3", "title" => :"$4", "labels" => :"$5"},
                :_}, [{:is_binary, :"$1"}], [{{:"$1", :"$2", :"$3", :"$4", :"$5"}}]}
            ]
          else
            [
              {{{:"$1", :"$2"}, %{"search_text" => :"$3", "title" => :"$4"}, :_},
               [{:is_binary, :"$1"}], [{{:"$1", :"$2", :"$3", :"$4", []}}]}
            ]
          end

        owner ->
          if labels? do
            [
              {{{{owner, :"$1"}, :"$2"},
                %{"search_text" => :"$3", "title" => :"$4", "labels" => :"$5"}, :_}, [],
               [{{:"$1", :"$2", :"$3", :"$4", :"$5"}}]}
            ]
          else
            [
              {{{{owner, :"$1"}, :"$2"}, %{"search_text" => :"$3", "title" => :"$4"}, :_}, [],
               [{{:"$1", :"$2", :"$3", :"$4", []}}]}
            ]
          end
      end
    end
  else
    # Project the searchable fields from Store's index so a keystroke never
    # copies ticket bodies or comments out of ETS.
    @ticket_text [
      {{{:"$1", :"$2"}, %{"search_text" => :"$3", "title" => :"$4"}, :_}, [],
       [{{:"$1", :"$2", :"$3", :"$4", []}}]}
    ]

    @ticket_text_and_labels [
      {{{:"$1", :"$2"}, %{"search_text" => :"$3", "title" => :"$4", "labels" => :"$5"}, :_}, [],
       [{{:"$1", :"$2", :"$3", :"$4", :"$5"}}]}
    ]

    defp ticket_projection(false), do: @ticket_text
    defp ticket_projection(true), do: @ticket_text_and_labels
  end

  defp ticket_matches(text, limit) do
    boards = Map.new(Store.boards(), &{&1.path, &1})
    query = String.downcase(text)
    pattern = :binary.compile_pattern(query)

    matching_labels =
      for {_path, board} <- boards,
          label <- board.labels,
          :binary.match(String.downcase(label), pattern) != :nomatch,
          into: MapSet.new(),
          do: label

    tickets =
      for {path, id} <- ticket_hits(query, pattern, matching_labels, limit),
          board = boards[path],
          ticket = Store.get_summary(path, id),
          do: {board, Map.take(ticket, ~w(id title))}

    errors =
      for {_path, board} <- boards, board.state in [:error, :missing], do: board

    {tickets, Enum.sort_by(errors, & &1.position)}
  end

  defp ticket_hits(_query, _pattern, _matching_labels, 0), do: []

  defp ticket_hits(query, pattern, matching_labels, limit) do
    query_bytes = byte_size(query)
    projection = ticket_projection(MapSet.size(matching_labels) > 0)

    {exact, prefixes, titles, text} =
      :ets.select(:ontic_bw_tickets, projection)
      |> Enum.reduce({[], [], [], []}, fn {path, id, search_text, title, labels},
                                          {exact, prefixes, titles, text} = hits ->
        key = {path, id}
        id_bytes = byte_size(id)
        higher = length(exact) + length(prefixes)

        # Store puts the lowercased id at the start of search_text.
        starts_with_query? =
          id_bytes >= query_bytes && binary_part(search_text, 0, query_bytes) == query

        cond do
          starts_with_query? && id_bytes == query_bytes ->
            if length(exact) < limit, do: {[key | exact], prefixes, titles, text}, else: hits

          higher >= limit ->
            hits

          starts_with_query? ->
            {exact, [key | prefixes], titles, text}

          higher + length(titles) >= limit ->
            hits

          :binary.match(search_text, pattern) != :nomatch ->
            if :binary.match(String.downcase(title || ""), pattern) != :nomatch do
              {exact, prefixes, [key | titles], text}
            else
              if length(text) < limit, do: {exact, prefixes, titles, [key | text]}, else: hits
            end

          length(text) < limit && Enum.any?(labels, &MapSet.member?(matching_labels, &1)) ->
            {exact, prefixes, titles, [key | text]}

          true ->
            hits
        end
      end)

    [exact, prefixes, titles, text]
    |> Enum.flat_map(&Enum.reverse/1)
    |> Enum.take(limit)
  end

  # Scored from the catalog's in-memory snapshot: an exact folder name or
  # repo key first, then a prefix, then a substring, newest activity first
  # within a tier. Only a hit asks Postgres which repos are already tracked.
  defp repo_matches(text, limit) do
    query = String.downcase(text)

    hits =
      for entry <- Repos.list(), tier = repo_tier(entry, query) do
        {{tier, -DateTime.to_unix(entry.last_activity_at, :microsecond), entry.repo_key}, entry}
      end

    tracked = tracked_keys(Enum.map(hits, fn {_rank, entry} -> entry.repo_key end))

    hits
    |> Enum.reject(fn {_rank, entry} -> MapSet.member?(tracked, entry.repo_key) end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.take(limit)
    |> Enum.map(&elem(&1, 1))
  end

  defp repo_tier(entry, query) do
    names = [String.downcase(entry.basename), String.downcase(entry.repo_key)]

    cond do
      query in names -> 0
      Enum.any?(names, &String.starts_with?(&1, query)) -> 1
      Enum.any?(names, &String.contains?(&1, query)) -> 2
      true -> nil
    end
  end

  defp tracked_keys([]), do: MapSet.new()

  defp tracked_keys(keys) do
    MapSet.new(Repo.all(from p in Project, where: p.repo_key in ^keys, select: p.repo_key))
  end
end
