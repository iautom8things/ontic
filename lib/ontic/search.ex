defmodule Ontic.Search do
  @moduledoc "Searches the places and records named in the command palette."
  import Ecto.Query

  alias Ontic.{Repo, Repos}
  alias Ontic.Agents.Agent
  alias Ontic.Bw.Store
  alias Ontic.Ontology.{Fact, FactSource, Node}
  alias Ontic.Projects.Project
  alias Ontic.Search.{PullRequests, Words}
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread
  alias Ontic.Workers.Worker

  # Whether a row holds a word, asked in the SQL of the build's database.
  @sql if Application.compile_env(:ontic, :db, :postgres) == :sqlite,
         do: Ontic.Search.Sqlite,
         else: Ontic.Search.Postgres

  @empty %{
    threads: [],
    projects: [],
    repos: [],
    agents: [],
    facts: [],
    sessions: [],
    tickets: [],
    ticket_errors: [],
    pull_requests: [],
    fleet: %{threads: [], workers: [], projects: [], pull_requests: []}
  }

  @groups [:threads, :projects, :agents, :facts, :sessions, :tickets, :pull_requests, :fleet]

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
  `:pull_requests` holds those a watch knows (`Ontic.Search.PullRequests`).
  `:fleet` holds the agents, workers, projects and pull requests of the owner's
  other machines that match, initially 5 of each, from their last snapshots in
  memory (`Ontic.Fleet.Remote.search/2`), so it sends nothing over the
  network.

  A row matches when it holds each word of the query, whole or as the start of
  a word, in whichever of its texts (`Ontic.Search.Words`). In each kind the
  exact name comes first, then rows whose own text holds the words whole, then
  those where one only starts a word, then what matched by other text, the
  newest first in each.

  Threads and workers match through the search indexes of the database, and
  facts through the union of what matches in facts, nodes and fact_sources, so
  none of them is read whole (ontic.web.shell.req.palette_streaming). Agents
  and projects are few, so their names are read.
  """
  def search(query, opts \\ []) do
    case Words.new(query) do
      %{words: []} ->
        @empty

      words ->
        limit = Keyword.get(opts, :limit, 12)

        fleet_limit = Keyword.get(opts, :fleet_limit, Keyword.get(opts, :limit, 5))

        opts
        |> Keyword.get(:only, @groups)
        |> Enum.reduce(@empty, fn key, acc ->
          count = if key == :fleet, do: fleet_limit, else: limit
          Map.merge(acc, group(key, words, count))
        end)
    end
  end

  @doc """
  How well `name` answers `query`, best first: 0 the name itself, 1 it starts
  with the query and holds its words whole, 2 it holds them whole, 3 and 4 the
  same where one only starts a word of the name, 5 found by other text.
  """
  @spec rank(String.t() | nil, String.t() | Words.t()) :: 0..5
  def rank(nil, _query), do: 5

  def rank(name, query) do
    words = Words.new(query)
    name = name |> String.trim() |> String.downcase()
    first? = String.starts_with?(name, words.text)

    case Words.match(name, words) do
      _ when name == words.text -> 0
      :whole -> if first?, do: 1, else: 2
      :start -> if first?, do: 3, else: 4
      nil -> 5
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

  defp group(:threads, words, limit) do
    agents = chat_agents(words, limit)
    threads = threads(words, limit)
    %{threads: Enum.take(agents ++ threads ++ workers(words, limit), limit)}
  end

  defp group(:agents, words, limit), do: %{agents: chat_agents(words, limit)}

  defp group(:projects, words, limit),
    do: %{projects: best(all_projects(), words, limit), repos: repo_matches(words, limit)}

  defp group(:facts, words, limit), do: %{facts: facts(words, limit)}
  defp group(:sessions, words, limit), do: %{sessions: sessions(words, limit)}

  defp group(:tickets, words, limit) do
    {tickets, errors} = ticket_matches(words, limit)
    %{tickets: tickets, ticket_errors: errors}
  end

  defp group(:pull_requests, words, limit),
    do: %{pull_requests: PullRequests.local(words, limit)}

  defp group(:fleet, words, limit), do: %{fleet: Ontic.Fleet.Remote.search(words.text, limit)}

  defp chat_agents(words, limit),
    do: all_agents() |> Enum.filter(&(&1.kind == :chat)) |> best(words, limit)

  defp all_agents, do: Repo.all(from a in Agent, order_by: [desc: a.inserted_at])

  defp all_projects,
    do: Repo.all(from p in Project, order_by: [desc: p.rail_pinned, desc: p.inserted_at])

  # Those of `rows` that hold the words, the best name first.
  defp best(rows, words, limit) do
    rows
    |> Enum.filter(&Words.match(names(&1), words))
    |> Enum.sort_by(&rank(&1.name, words))
    |> Enum.take(limit)
  end

  defp names(%Agent{} = agent), do: "#{agent.name} #{agent.slug}"

  defp names(%Project{} = project) do
    folder = project.workdir && Path.basename(project.workdir)
    Enum.join([project.name, project.slug, project.repo_key, folder, project.description], " ")
  end

  # The ids of the `rows` that hold one word.
  defp with_word(rows, word),
    do: for(row <- rows, Regex.match?(word.start, names(row)), do: row.id)

  # A thread matches on its title or branch, a word of its description, or
  # through its PM or its project. Plain and standalone threads have no project,
  # so every title the rail shows is found.
  defp threads(words, limit) do
    agents = all_agents()
    projects = all_projects()

    found =
      every(words, fn word ->
        by_agent = with_word(agents, word)
        by_project = with_word(projects, word)

        dynamic(
          [row: t],
          ^@sql.holds(:threads, :label, word, :start) or
            ^@sql.holds(:threads, :description, word, :start) or t.agent_id in ^by_agent or
            t.project_id in ^by_project
        )
      end)

    Repo.all(
      from t in Thread,
        as: :row,
        join: a in Agent,
        on: a.id == t.agent_id,
        left_join: p in Project,
        on: p.id == t.project_id,
        where: is_nil(t.archived_at),
        where: ^found,
        order_by:
          ^[desc: dynamic([row: t], fragment("lower(coalesce(?, ''))", t.title) == ^words.text)],
        order_by: ^by_words(words, &@sql.holds(:threads, :label, &1, &2)),
        order_by: [desc: t.inserted_at],
        limit: ^limit,
        select: %{thread: t, agent: a, project: p}
    )
  end

  defp workers(words, limit) do
    holds = &@sql.holds(:workers, :label, &1, &2)

    Repo.all(
      from w in Worker,
        as: :row,
        where: ^every(words, &holds.(&1, :start)),
        order_by: [
          desc:
            fragment("lower(coalesce(?, ''))", w.title) == ^words.text or
              fragment("lower(?)", w.ticket_ref) == ^words.text
        ],
        order_by: ^by_words(words, holds),
        order_by: [desc: w.inserted_at],
        limit: ^limit
    )
  end

  # The standing facts of projects that hold each word in their value, in the
  # name of a node on either end or in an excerpt they cite. Each arm of the
  # union reads its own index.
  defp project_facts(words, limit) do
    shown = fn word, how ->
      nodes = nodes(word, how)

      dynamic(
        [row: f],
        ^@sql.holds(:facts, :value_text, word, how) or f.subject_id in subquery(nodes) or
          f.object_node_id in subquery(nodes)
      )
    end

    Repo.all(
      from f in Fact,
        as: :row,
        where: ^every(words, &dynamic([row: f], f.id in subquery(fact_ids(&1)))),
        where: not is_nil(f.project_id) and f.status != :replaced and is_nil(f.retired_at),
        order_by: ^by_words(words, shown),
        order_by: [desc: f.inserted_at],
        limit: ^limit,
        preload: [:subject, :object_node]
    )
  end

  defp fact_ids(word) do
    nodes = nodes(word, :start)

    by_value =
      from f in Fact,
        as: :row,
        where: ^@sql.holds(:facts, :value_text, word, :start),
        select: f.id

    by_subject = from f in Fact, where: f.subject_id in subquery(nodes), select: f.id
    by_object = from f in Fact, where: f.object_node_id in subquery(nodes), select: f.id

    by_excerpt =
      from s in FactSource,
        as: :row,
        where: ^@sql.holds(:fact_sources, :excerpt, word, :start),
        select: s.fact_id

    by_value |> union(^by_subject) |> union(^by_object) |> union(^by_excerpt)
  end

  defp nodes(word, how) do
    from n in Node,
      as: :row,
      where: is_nil(n.retired_at) and is_nil(n.merged_into_id),
      where: ^@sql.holds(:nodes, :label, word, how),
      select: n.id
  end

  # A row must meet the condition of every word.
  defp every(%{words: words}, condition),
    do: words |> Enum.map(condition) |> Enum.reduce(&dynamic(^&2 and ^&1))

  # Rows that hold the words whole come first, then those where one starts a word.
  # Postgres would put a condition that is null, as for a fact with no object, on top.
  defp by_words(words, holds) do
    for how <- [:whole, :start],
        do: {:desc, dynamic(coalesce(^every(words, &holds.(&1, how)), false))}
  end

  # A session matches through its agent, its project or its worker, found
  # first, or by its ticket ref typed whole.
  defp sessions(words, limit) do
    agent_ids = all_agents() |> best(words, 100) |> Enum.map(& &1.id)
    project_ids = all_projects() |> best(words, 100) |> Enum.map(& &1.id)
    refs = words |> workers(100) |> Enum.map(& &1.ticket_ref)

    agent_ids |> session_query(project_ids, [words.text | refs], limit) |> Repo.all()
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

  defp facts(words, limit) do
    facts = project_facts(words, limit)

    projects =
      Repo.all(from p in Project, where: p.id in ^Enum.map(facts, & &1.project_id))
      |> Map.new(&{&1.id, &1})

    for fact <- facts, project = projects[fact.project_id], do: {fact, project}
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

  defp ticket_matches(words, limit) do
    boards = Map.new(Store.boards(), &{&1.path, &1})

    labels? =
      for {_path, board} <- boards, label <- board.labels, reduce: false do
        any? -> any? or Enum.any?(words.words, &Regex.match?(&1.start, label))
      end

    tickets =
      for {path, id} <- ticket_hits(words, labels?, limit),
          board = boards[path],
          ticket = Store.get_summary(path, id),
          do: {board, Map.take(ticket, ~w(id title))}

    errors =
      for {_path, board} <- boards, board.state in [:error, :missing], do: board

    {tickets, Enum.sort_by(errors, & &1.position)}
  end

  # The id typed whole or its start first, then the title, then other text, and
  # whole words before the start of one in each.
  defp ticket_hits(words, labels?, limit) do
    # A cheap look at the bytes leaves few texts for the rule itself.
    parts =
      for word <- words.words,
          part <- if(word.runs == [], do: [word.text], else: word.runs),
          do: part

    parts = for part <- Enum.uniq(parts), do: :binary.compile_pattern(part)

    :ets.select(:ontic_bw_tickets, ticket_projection(labels?))
    |> Enum.flat_map(fn {path, id, search_text, title, labels} ->
      text =
        if labels == [],
          do: search_text,
          else: String.downcase(Enum.join([search_text | labels], " "))

      with true <- Enum.all?(parts, &(:binary.match(text, &1) != :nomatch)),
           found when found != nil <- Words.match(text, words) do
        id_rank = rank(id, words)
        name_rank = min(rank(title, words), if(id_rank < 5, do: 4, else: 5))

        tier =
          cond do
            id_rank == 0 -> 0
            String.starts_with?(String.downcase(id), words.text) -> 1
            name_rank < 5 -> 2 + name_rank
            found == :whole -> 7
            true -> 8
          end

        [{tier, {path, id}}]
      else
        _no_match -> []
      end
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.take(limit)
    |> Enum.map(&elem(&1, 1))
  end

  # Scored from the catalog's in-memory snapshot: an exact folder name or repo
  # key first, then as names rank, newest activity first within a tier. Only a
  # hit asks the database which repos are already tracked.
  defp repo_matches(words, limit) do
    hits =
      for entry <- Repos.list(), Words.match("#{entry.basename} #{entry.repo_key}", words) do
        tier = min(rank(entry.basename, words), rank(entry.repo_key, words))
        {{tier, -DateTime.to_unix(entry.last_activity_at, :microsecond), entry.repo_key}, entry}
      end

    tracked = tracked_keys(Enum.map(hits, fn {_rank, entry} -> entry.repo_key end))

    hits
    |> Enum.reject(fn {_rank, entry} -> MapSet.member?(tracked, entry.repo_key) end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.take(limit)
    |> Enum.map(&elem(&1, 1))
  end

  defp tracked_keys([]), do: MapSet.new()

  defp tracked_keys(keys) do
    MapSet.new(Repo.all(from p in Project, where: p.repo_key in ^keys, select: p.repo_key))
  end
end
