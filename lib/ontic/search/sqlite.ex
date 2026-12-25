defmodule Ontic.Search.Sqlite do
  @moduledoc """
  Text search on a SQLite build, over the tables of `Ontic.Search.Index`. It
  answers what `Ontic.Search` and `Ontic.Ontology` ask of pg_trgm and tsvector
  on Postgres: rows that hold each word of a text, a part of it, or a near
  spelling, best spelling first.

  The database finds the rows of the caller's own query that may match and counts
  the trigrams each shares with the text. That count sets the highest score a row
  can have, so Elixir scores rows from the top and stops once no other can place.
  The caller's query decides which rows count, so one it leaves out is never scored,
  counted or loaded, and takes no other row's place.

  A text reaches SQLite only as letters and digits in quotes, or as a `LIKE`
  pattern, so none of it is ever read as search syntax.
  """

  import Ecto.Query
  import Ontic.Repo.Dialect, only: [least: 2]

  alias Ontic.Agents.Agent
  alias Ontic.Ontology.{Fact, FactSource, Node}
  alias Ontic.Projects.Project
  alias Ontic.Repo
  alias Ontic.Search.{Index, Trigram}
  alias Ontic.Threads.Thread
  alias Ontic.Workers.Worker

  # Past this many characters a text says nothing more about what it looks for,
  # and SQLite refuses a very long pattern.
  @longest 1_000
  @first_page 200
  # pg_trgm's own limit for two names that are close.
  @near_name 0.3
  @near_batch 10

  # How each source checks a pattern against its row, for a part of a word or
  # one too short for a trigram. `:columns` are those of its trigram table that
  # it searches, the first for near spellings.
  like = &"#{&1} LIKE @ ESCAPE '\\'"

  @sources %{
    agents: [table: "agents", columns: ~w(label), like: like.(Index.text("agents", :label, "t"))],
    projects: [
      table: "projects",
      columns: ~w(label),
      like: like.(Index.text("projects", :label, "t"))
    ],
    threads: [
      table: "threads",
      columns: ~w(label),
      like: like.(Index.text("threads", :label, "t"))
    ],
    workers: [
      table: "workers",
      columns: ~w(label),
      like: like.(Index.text("workers", :label, "t"))
    ],
    node_names: [table: "nodes", columns: ~w(name_key), like: like.("t.name_key")],
    nodes: [
      table: "nodes",
      columns: ~w(name_key aliases),
      like:
        "(#{like.("t.name_key")} OR EXISTS (SELECT 1 FROM json_each(t.alias_keys) a WHERE #{like.("a.value")}))"
    ],
    facts: [table: "facts", columns: ~w(value_text), like: like.("t.value_text")]
  }

  # What to look for: the text as typed, its key for spelling, which is its lower
  # case form, and the lowest near score.
  defp search(text, key, threshold) do
    # A letter may carry any number of marks, so this counts code points.
    cut =
      &(&1
        |> String.replace_invalid("")
        |> String.codepoints()
        |> Enum.take(@longest)
        |> Enum.join())

    %{text: cut.(text), key: cut.(key), threshold: threshold}
  end

  # The rows of `source` that may match, as `id`, `sure` (1 when a word or a part
  # matches, so no score can rule the row out) and `shared`, how many of the key's
  # trigrams it holds. A row that is not sure holds at least `least` of them.
  defp hits(source, search, least) do
    %{table: table, columns: columns} = source(source)
    part = search.key |> Index.spread() |> String.trim()

    # A trigram table finds no part shorter than a trigram, so that reads each row.
    {parts, scans} =
      if length(String.codepoints(part)) >= 3,
        do: {[["{#{Enum.join(columns, " ")}} : #{quoted(part)}", loose(search.key)]], []},
        else: {[], search.key |> letter_cases() |> Enum.map(&like/1)}

    grams = for gram <- uniq_grams(search.key), do: "{#{hd(columns)}} : #{quoted(gram)}"
    hits_in(source, [words(table, search.text), parts, scans, grams, least])
  end

  defp source(source), do: Map.new(Map.fetch!(@sources, source))

  for {source, opts} <- @sources do
    words = "search_#{opts[:table]}_words"
    grams = "search_#{opts[:table]}_grams"
    like = &String.replace(opts[:like], "@", &1)

    sql = """
    (SELECT t.id AS id, h.sure AS sure, h.shared AS shared FROM (
      SELECT place, max(sure) AS sure, max(shared) AS shared FROM (
        SELECT w.rowid AS place, 1 AS sure, 0 AS shared
        FROM json_each(?) q CROSS JOIN #{words} w ON w.#{words} MATCH q.value
        UNION ALL
        SELECT t.rowid, 1, 0
        FROM json_each(?) q CROSS JOIN #{grams} g ON g.#{grams} MATCH q.value ->> 0
        CROSS JOIN #{opts[:table]} t ON t.rowid = g.rowid AND #{like.("(q.value ->> 1)")}
        UNION ALL
        SELECT t.rowid, 1, 0
        FROM json_each(?) q CROSS JOIN #{opts[:table]} t ON #{like.("q.value")}
        UNION ALL
        SELECT g.rowid, 0, count(*)
        FROM json_each(?) q CROSS JOIN #{grams} g ON g.#{grams} MATCH q.value
        GROUP BY g.rowid)
      GROUP BY place HAVING max(sure) = 1 OR max(shared) >= ?) h
    CROSS JOIN #{opts[:table]} t ON t.rowid = h.place)
    """

    defp hits_in(unquote(source), [words, parts, scans, grams, least]) do
      from h in fragment(
             unquote(sql),
             ^Jason.encode!(words),
             ^Jason.encode!(parts),
             ^Jason.encode!(scans),
             ^Jason.encode!(grams),
             ^least
           ),
           select: %{id: h.id, sure: h.sure, shared: h.shared}
    end
  end

  # The ids of the rows of a table that hold every word of a search.
  for table <- ~w(nodes fact_sources) do
    words = "search_#{table}_words"

    sql = """
    (SELECT t.id AS id FROM json_each(?) q CROSS JOIN #{words} w ON w.#{words} MATCH q.value
     CROSS JOIN #{table} t ON t.rowid = w.rowid)
    """

    defp with_words(unquote(table), search) do
      matches = Jason.encode!(words(unquote(table), search.text))
      from h in fragment(unquote(sql), ^matches), select: h.id
    end
  end

  # One match for each column, since a row must hold all the words in one of them.
  # SQLite ends a word at most marks, as in Hindi, and looks for what it splits as
  # a phrase. Words side by side must all match, less any it finds no letter in.
  defp words(table, text) do
    words =
      for [word] <- Regex.scan(~r/[\p{L}\p{N}][\p{L}\p{N}\p{M}]*/u, text), uniq: true, do: word

    columns = if words == [], do: [], else: Keyword.keys(Index.tables()[table][:words])
    for column <- columns, do: "{#{column}} : (#{Enum.map_join(words, " ", &quoted/1)})"
  end

  defp quoted(text), do: ~s("#{String.replace(text, ~s("), ~s(""))}")

  defp like(key), do: "%" <> String.replace(key, ~w(\\ % _), &("\\" <> &1)) <> "%"

  # LIKE folds only ASCII letters. The trigram table has already matched the
  # others in any case, so here each may be any character.
  defp loose(key),
    do: Regex.replace(~r/[^\x00-\x7F]/u, like(key), &if(&1 =~ ~r/\p{L}/u, do: "_", else: &1))

  # A key too short for a trigram has at most two letters. A mark can have an upper
  # case too, but there is no limit to those.
  defp letter_cases(key) do
    key
    |> String.codepoints()
    |> Enum.reduce([""], fn letter, texts ->
      cases =
        if letter =~ ~r/[^\x00-\x7F\p{M}]/u,
          do: Enum.uniq([letter, String.upcase(letter)]),
          else: [letter]

      for text <- texts, form <- cases, do: text <> form
    end)
  end

  ## The palette

  @doc "Rows of `source`, `:agents` or `:projects`, by name."
  @spec named(Ecto.Queryable.t(), atom(), String.t(), pos_integer(), keyword()) :: [struct()]
  def named(query, source, text, limit, order \\ [desc: :inserted_at]) do
    search = search(text, String.downcase(text), 0.4)
    label = Map.fetch!(%{agents: &agent_labels/1, projects: &project_labels/1}, source)
    ties = for {way, field} <- order, do: {way, dynamic([row: r], field(r, ^field))}

    from(r in query, as: :row)
    |> top(:row, candidates(source, search), search, limit, ties, label)
  end

  for {name, source} <- [agent_labels: "agents", project_labels: "projects"] do
    label = Index.text(source, :label, "t")
    sql = "(SELECT t.id AS id, #{label} AS label FROM #{source} t)"

    defp unquote(name)(ids),
      do:
        from(l in fragment(unquote(sql)),
          where: l.id in subquery(ids),
          select: {l.id, l.label, l.label}
        )
  end

  @doc "Open threads by title, branch or description, and those of the agents and projects given."
  @spec threads(String.t(), pos_integer(), [Ecto.UUID.t()], [Ecto.UUID.t()]) :: [map()]
  def threads(text, limit, agent_ids, project_ids) do
    search = search(text, String.downcase(text), 0.4)

    others = [
      from(t in Thread, where: t.agent_id in ^agent_ids, select: %{id: t.id, sure: 1, shared: 0}),
      from(t in Thread,
        where: t.project_id in ^project_ids,
        select: %{id: t.id, sure: 1, shared: 0}
      )
    ]

    query =
      from t in Thread,
        as: :thread,
        join: a in Agent,
        as: :agent,
        on: a.id == t.agent_id,
        left_join: p in Project,
        as: :project,
        on: p.id == t.project_id,
        where: is_nil(t.archived_at)

    # The score reads the agent's and the project's name as well, so a thread
    # shares at most what the three share.
    shared =
      dynamic(
        [hit: h, agent_hit: a, project_hit: p],
        h.shared + coalesce(a.shared, 0) + coalesce(p.shared, 0)
      )

    texts = fn ids ->
      from t in Thread,
        join: a in Agent,
        on: a.id == t.agent_id,
        left_join: p in Project,
        on: p.id == t.project_id,
        where: t.id in subquery(ids),
        select:
          {t.id, fragment("concat_ws(' ', ?, ?)", t.title, t.worktree_branch),
           fragment("concat_ws(' ', ?, ?, ?, ?)", t.title, a.name, p.name, t.worktree_branch)}
    end

    ties = [desc: dynamic([thread: t], t.inserted_at)]

    rows =
      from([agent: a, project: p] in query,
        left_join: ah in subquery(candidates(:agents, search, [], 1)),
        as: :agent_hit,
        on: ah.id == a.id,
        left_join: ph in subquery(candidates(:projects, search, [], 1)),
        as: :project_hit,
        on: ph.id == p.id
      )
      |> rows(:thread, candidates(:threads, search, others), search, ties, shared)

    from([thread: t, agent: a, project: p] in query,
      select: %{thread: t, agent: a, project: p}
    )
    |> load(:thread, best(rows, search, limit, texts), limit, ties)
  end

  @doc "Workers by title, ticket or the folder of their worktree."
  @spec workers(String.t(), pos_integer()) :: [Worker.t()]
  def workers(text, limit) do
    search = search(text, String.downcase(text), 0.4)
    ties = [desc: dynamic([worker: w], w.inserted_at)]

    from(w in Worker, as: :worker)
    |> top(:worker, candidates(:workers, search), search, limit, ties, &worker_labels/1)
  end

  worker_label = Index.text("workers", :label, "t")

  defp worker_labels(ids) do
    from l in fragment(unquote("(SELECT t.id AS id, #{worker_label} AS label FROM workers t)")),
      where: l.id in subquery(ids),
      select: {l.id, l.label, l.label}
  end

  @doc "Standing project facts by value, by a node on either end, or by an excerpt they cite."
  @spec project_facts(String.t(), pos_integer()) :: [Fact.t()]
  def project_facts(text, limit) do
    search = search(text, Node.normalize(text), 0.4)

    nodes =
      from(n in Node, as: :node, where: is_nil(n.retired_at) and is_nil(n.merged_into_id))
      |> rows(:node, candidates(:node_names, search), search, [])
      |> matching(search, &name_keys/1)
      |> Enum.map(& &1.id)
      |> ids()

    others = [
      from(f in Fact,
        where: f.subject_id in subquery(nodes),
        select: %{id: f.id, sure: 1, shared: 0}
      ),
      from(f in Fact,
        where: not is_nil(f.object_node_id) and f.object_node_id in subquery(nodes),
        select: %{id: f.id, sure: 1, shared: 0}
      ),
      from(s in FactSource,
        where: s.id in subquery(with_words("fact_sources", search)),
        select: %{id: s.fact_id, sure: 1, shared: 0}
      )
    ]

    from(f in Fact,
      as: :fact,
      where: not is_nil(f.project_id) and f.status != :replaced and is_nil(f.retired_at)
    )
    |> top(
      :fact,
      candidates(:facts, search, others),
      search,
      limit,
      [desc: dynamic([fact: f], f.inserted_at)],
      &values/1,
      &preload(&1, [:subject, :object_node])
    )
  end

  ## The ontology

  @doc "A page of the nodes of `query` that match, closest first, and how many more do."
  @spec nodes(Ecto.Query.t(), String.t(), pos_integer()) :: {[Node.t()], non_neg_integer()}
  def nodes(query, text, limit) do
    search = search(text, Node.normalize(text), 0.6)
    ties = [desc: dynamic([node: n], n.inserted_at)]
    page(query, :node, candidates(:nodes, search), search, limit, ties, &name_keys/1, & &1)
  end

  @doc """
  `nodes/3` for facts, which match by value, by a word of a node on either end or
  by an excerpt they cite. `sources` has the sources whose excerpts count.
  """
  @spec facts(Ecto.Query.t(), String.t(), pos_integer(), Ecto.Query.t(), (Ecto.Query.t() ->
                                                                            Ecto.Query.t())) ::
          {[Fact.t()], non_neg_integer()}
  def facts(query, text, limit, sources, prepare) do
    search = search(text, Node.normalize(text), 0.6)
    nodes = with_words("nodes", search)

    others = [
      from(f in Fact,
        where: f.subject_id in subquery(nodes),
        select: %{id: f.id, sure: 1, shared: 0}
      ),
      from(f in Fact,
        where: not is_nil(f.object_node_id) and f.object_node_id in subquery(nodes),
        select: %{id: f.id, sure: 1, shared: 0}
      ),
      from(s in FactSource,
        join: so in subquery(sources),
        on: so.id == s.source_id,
        where: s.id in subquery(with_words("fact_sources", search)),
        select: %{id: s.fact_id, sure: 1, shared: 0}
      )
    ]

    ties = [desc: dynamic([fact: f], f.inserted_at), asc: dynamic([fact: f], f.ref)]

    page(
      query,
      :fact,
      candidates(:facts, search, others),
      search,
      limit,
      ties,
      &values/1,
      prepare
    )
  end

  defp name_keys(ids),
    do: from(n in Node, where: n.id in subquery(ids), select: {n.id, n.name_key, n.name_key})

  defp values(ids),
    do: from(f in Fact, where: f.id in subquery(ids), select: {f.id, f.value_text, f.value_text})

  @doc """
  The pairs of standing nodes of one kind and domain whose names have a similarity
  of 0.3 or more, one of each pair from `scoped`, as rows of `lo`, `hi` and
  `similarity`.
  """
  @spec near_pairs(Ecto.Query.t()) :: Ecto.Query.t()
  def near_pairs(scoped) do
    scoped = Repo.all(from n in scoped, where: is_nil(n.retired_at), select: {n.id, n.name_key})
    common = scoped |> Enum.flat_map(fn {_, name} -> uniq_grams(name) end) |> Enum.frequencies()

    found =
      for some <- Enum.chunk_every(scoped, @near_batch),
          {id, name, other_id, other} <- Repo.all(sharing(some, common)),
          score = Trigram.similarity(name, other),
          score >= @near_name,
          into: %{},
          do: {{min(id, other_id), max(id, other_id)}, score}

    pairs = for {{lo, hi}, score} <- found, do: [lo, hi, score]

    from p in fragment(
           "(SELECT value ->> 0 AS lo, value ->> 1 AS hi, value ->> 2 AS similarity FROM json_each(?))",
           ^Jason.encode!(pairs)
         ),
         select: %{
           lo: type(p.lo, Ecto.UUID),
           hi: type(p.hi, Ecto.UUID),
           similarity: type(p.similarity, :float)
         }
  end

  # Two names that close share at least that part of either's trigrams. Rows are
  # many for the most common ones, so this leaves out two thirds as many as
  # two names must share, and asks for the rest of them.
  defp sharing(nodes, common) do
    names =
      for {id, name} <- nodes, grams = uniq_grams(name), grams != [] do
        least = ceil(@near_name * length(grams) - 1.0e-9)
        left_out = div(least * 2, 3)
        rare = grams |> Enum.sort_by(&common[&1]) |> Enum.drop(-left_out)
        [id, least - left_out, Enum.map(rare, &"{name_key} : #{quoted(&1)}")]
      end

    from p in fragment(
           """
           (SELECT a.id AS id, a.name_key AS name, b.id AS other_id, b.name_key AS other FROM (
              SELECT q.value ->> 0 AS id, g.rowid AS place
              FROM json_each(?) q CROSS JOIN json_each(q.value, '$[2]') m
              CROSS JOIN search_nodes_grams g ON g.search_nodes_grams MATCH m.value
              GROUP BY q.key, g.rowid HAVING count(*) >= q.value ->> 1) h
            CROSS JOIN nodes a ON a.id = h.id
            CROSS JOIN nodes b ON b.rowid = h.place AND b.id <> a.id AND b.kind_key = a.kind_key
              AND b.domain = a.domain AND b.retired_at IS NULL)
           """,
           ^Jason.encode!(names)
         ),
         select: {p.id, p.name, p.other_id, p.other}
  end

  ## Ranking

  # The rows that may match: those of the source, and those of `others`, which
  # match for a reason of their own but still need their count of trigrams. The
  # grouping also makes SQLite find them once, not again for each row it joins.
  defp candidates(source, search, others \\ [], least \\ nil) do
    least = least || least(search)
    hits = hits(source, search, if(others == [], do: least, else: 1))

    from h in subquery(Enum.reduce(others, hits, &union_all(&2, ^&1))),
      group_by: h.id,
      having: max(h.sure) == 1 or max(h.shared) >= ^least,
      select: %{id: h.id, sure: max(h.sure), shared: max(h.shared)}
  end

  # A page of `query`'s matches, best first, and how many more there are.
  # `name` is the binding of the rows, `ties` orders those with one score, and
  # `texts` gives for a query of ids the text to match and the one to score.
  defp page(query, name, candidates, search, limit, ties, texts, prepare) do
    matching = query |> rows(name, candidates, search, ties) |> matching(search, texts)
    scores = best(matching, search, limit, texts)
    rows = query |> prepare.() |> load(name, scores, limit, ties)
    {rows, max(length(matching) - length(rows), 0)}
  end

  # The page alone. With no count to give, it reads only the texts that can place.
  defp top(query, name, candidates, search, limit, ties, texts, prepare \\ & &1) do
    scores = query |> rows(name, candidates, search, ties) |> best(search, limit, texts)
    query |> prepare.() |> load(name, scores, limit, ties)
  end

  # The rows that may match, those that share the most trigrams first.
  defp rows(query, name, candidates, search, ties, shared \\ dynamic([hit: h], h.shared)) do
    # A row with more than all of them has no higher ceiling, only later ties.
    wanted = length(uniq_grams(search.key))

    from(q in query,
      join: h in subquery(candidates),
      as: :hit,
      on: h.id == as(^name).id,
      order_by: ^[{:desc, dynamic(least(^shared, ^wanted))} | ties],
      select: %{id: h.id, sure: h.sure}
    )
    |> select_merge(^%{shared: shared})
    |> Repo.all()
  end

  # Those of `rows` that do match.
  defp matching(rows, search, texts) do
    wanted = Trigram.set(search.key)

    near =
      for {id, text, _scored} <- texts(for(%{id: id, sure: 0} <- rows, do: id), texts),
          near?(wanted, text, search),
          into: MapSet.new(),
          do: id

    for row <- rows, row.sure == 1 or MapSet.member?(near, row.id), do: %{row | sure: 1}
  end

  defp near?(wanted, text, search),
    do: Trigram.word_similarity(wanted, text || "") >= search.threshold

  # The scores of enough matching rows to hold the best `limit`. A run of a text's
  # trigrams never scores over the part of the search's trigrams it shares.
  defp best(rows, search, limit, texts) do
    wanted = Trigram.set(search.key)
    ceiling = &Trigram.ceiling(&1.shared, map_size(wanted))

    score = fn row, text, scored ->
      found = Trigram.word_similarity(wanted, scored || "")

      # The two texts are often one, which its score has checked already.
      if row.sure == 1 or (text == scored and found >= search.threshold) or
           (text != scored and near?(wanted, text, search)),
         do: [{row.id, found, ceiling.(row)}],
         else: []
    end

    score_from(rows, @first_page, [], limit, ceiling, score, texts)
  end

  defp score_from(rows, count, done, limit, ceiling, score, texts) do
    {now, later} = Enum.split(rows, count)
    now = Map.new(now, &{&1.id, &1})

    scored =
      for {id, text, scored} <- texts(Map.keys(now), texts),
          found <- score.(now[id], text, scored),
          do: found

    done = scored ++ done

    if later == [] or settled?(done, ceiling.(hd(later)), limit),
      do: Map.new(done, fn {id, score, _ceiling} -> {id, score} end),
      else: score_from(later, count * 2, done, limit, ceiling, score, texts)
  end

  # Rows with one ceiling come in the order of the ties, so one that reached it
  # stays ahead of each such row still to come.
  defp settled?(done, next, limit) do
    Enum.count(done, fn {_id, score, ceiling} ->
      score > next or (score == next and ceiling == next)
    end) >= limit
  end

  defp load(query, name, scores, limit, ties) do
    Repo.all(
      from q in query,
        join: s in fragment("json_each(?)", ^Jason.encode!(scores)),
        as: :score,
        on: s.key == as(^name).id,
        order_by: ^[{:desc, dynamic([score: s], s.value)} | ties],
        limit: ^limit
    )
  end

  defp texts([], _texts), do: []
  defp texts(ids, texts), do: ids |> ids() |> texts.() |> Repo.all()

  # One parameter however long the list is, since SQLite takes 32,766.
  defp ids(ids), do: from(i in fragment("json_each(?)", ^Jason.encode!(ids)), select: i.value)

  defp uniq_grams(text), do: text |> Trigram.trigrams() |> Enum.uniq()

  defp least(search), do: max(1, ceil(search.threshold * length(uniq_grams(search.key)) - 1.0e-9))
end
