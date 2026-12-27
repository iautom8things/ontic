defmodule Ontic.Memory do
  @moduledoc """
  Memory in plain sentences (ontic.ontology.req.remember and .recall), over the ontology.

  `remember/2` keeps one sentence as a decision, a rule or a trap. `recall/3`
  answers a question with the sentences that fit it best. `lines/2` is how both,
  and the list an agent starts with, word a fact: a sentence that can be read
  alone, then its kind, who said it, when and where from.
  """
  import Ecto.Query

  alias Ontic.{Agents, Ledger, Ontology, Repo}
  alias Ontic.Ontology.{Fact, FactSource, LinkKind, Resolver}
  alias Ontic.Projects.Project
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread

  @types ~w(decision rule trap)
  @longest 1_000
  @why_longest 200
  @recall_limit 8
  @words_max 10
  @hits 60

  @type line :: %{
          ref: String.t(),
          kind: String.t(),
          sentence: String.t(),
          why: String.t() | nil,
          who: String.t(),
          at: DateTime.t(),
          from: String.t() | nil
        }

  @doc "What a sentence can be."
  @spec types() :: [String.t()]
  def types, do: @types

  @doc """
  Keeps one sentence for `:project`, or everywhere without one. See
  `Ontic.Ontology.remember/2` for the attributes. `:type` may also be `note`,
  for a plain fact. `{:error, text}` says in words what to change.
  """
  @spec remember(Ledger.actor(), map()) :: {:ok, map()} | {:error, term()}
  def remember(actor, attrs) do
    text = attrs[:text] |> to_string() |> squish()
    why = attrs[:why] && squish(attrs[:why])

    cond do
      text == "" ->
        {:error, "Write one sentence to remember."}

      String.length(text) > @longest ->
        {:error, "Keep it to one sentence of at most #{@longest} characters."}

      is_binary(why) and String.length(why) > @why_longest ->
        {:error, "Keep why to at most #{@why_longest} characters."}

      attrs[:type] not in ["note" | @types] ->
        {:error, "It is one of decision, rule or trap."}

      true ->
        Ontology.remember(actor, %{attrs | text: text} |> Map.put(:why, why))
    end
  end

  @doc """
  The type and the sentence of what a person typed: `trap: The staging data is
  reset every Monday` names its type. Without one it is a rule.
  """
  @spec parse(String.t()) :: {String.t(), String.t()}
  def parse(typed) do
    case Regex.run(~r/\A\s*(decision|rule|trap)\s*:\s*(.*)\z/isu, typed) do
      [_, type, text] -> {String.downcase(type), String.trim(text)}
      nil -> {"rule", String.trim(typed)}
    end
  end

  ## Recall

  # Words that say nothing about what is asked.
  @empty_words MapSet.new(~w(
    a about after all an and any are as at be been before but by can could decide decided decision
    did do does for from had has have how i if in into is it its me my not of on or our
    should so that the their them then there these they this to us use used was we were what when
    where which who why will with would you your
  ))

  @doc """
  The standing sentences that fit `question` best, best first, at most `:limit`
  (#{@recall_limit}). `:as` is the reader's scope. With `:project` it reads that project
  and what is kept everywhere, without one all the scope allows.

  Each word of the question counts by how rare it is, and more when it stands in
  the sentence itself than when only a near spelling or a source matches. What a
  person said and what was kept on purpose comes before the rest.
  """
  @spec recall(String.t(), keyword()) :: [line()]
  def recall(question, opts) do
    scope = Keyword.fetch!(opts, :as)
    project = opts[:project]

    scored =
      for {word, facts, weight} <- hits(words(question), scope, project),
          fact <- facts,
          reduce: %{} do
        acc ->
          points = if says?(fact, word), do: weight, else: weight / 3
          Map.update(acc, fact.id, {points, fact}, fn {sum, fact} -> {sum + points, fact} end)
      end

    ranked =
      scored
      |> Map.values()
      |> Enum.reject(fn {_, fact} -> Resolver.quiet?(fact) end)
      |> Enum.map(fn {points, fact} -> {points * worth(fact), fact} end)
      |> Enum.sort_by(fn {points, fact} -> {-points, -DateTime.to_unix(at(fact)), fact.ref} end)

    best = with [{points, _} | _] <- ranked, do: points, else: (_ -> 0)

    ranked
    |> Enum.take_while(fn {points, _} -> points >= best * 0.4 end)
    |> Enum.take(opts[:limit] || @recall_limit)
    |> Enum.map(&elem(&1, 1))
    |> lines(scope)
  end

  defp words(question) do
    found =
      for [word] <- Regex.scan(~r/[\p{L}\p{N}][\p{L}\p{N}_.-]*[\p{L}\p{N}]|\p{N}/u, question),
          uniq: true,
          do: String.downcase(word)

    case Enum.reject(found, &MapSet.member?(@empty_words, &1)) do
      [] -> found
      words -> words
    end
    |> Enum.sort_by(&(-String.length(&1)))
    |> Enum.take(@words_max)
  end

  defp hits(words, scope, project) do
    for word <- words do
      %{facts: facts, more: more} =
        Ontology.search(word, [as: scope, limit: @hits] ++ filter(project))

      everywhere =
        if project,
          do:
            Ontology.search(word, as: scope, limit: @hits).facts
            |> Enum.filter(&(&1.project_id == nil)),
          else: []

      facts = Enum.uniq_by(facts ++ everywhere, & &1.id)
      {word, facts, 1 / :math.log2(length(facts) + more.facts + 2)}
    end
  end

  defp filter(nil), do: []
  defp filter(%Project{id: id}), do: [project_id: id]

  defp says?(fact, word),
    do: String.contains?(String.downcase("#{fact.subject.name} #{object(fact)}"), word)

  defp worth(fact) do
    cond do
      fact.review in [:confirmed, :corrected] -> 1.5
      type(fact) in @types -> 1.3
      true -> 1
    end
  end

  ## Wording

  @doc "`facts` as lines, in their order. Each needs its subject and object loaded."
  @spec lines([Fact.t()], term()) :: [line()]
  def lines(facts, scope) do
    ids = Enum.map(facts, & &1.id)
    authors = authors(ids)
    sources = sources(ids, scope)
    labels = Map.new(Repo.all(from k in LinkKind, select: {k.key, k.label}))
    replaced = Resolver.replacing(for(f <- facts, do: f.subject_id), reader(scope))

    for fact <- facts do
      from = Map.get(sources, fact.id, [])

      %{
        ref: fact.ref,
        kind: type(fact),
        sentence: sentence(fact, from, labels) <> superseded(replaced[fact.subject_id]),
        why: fact.qualifiers["note"],
        who: who(fact, authors[fact.id]),
        at: at(fact),
        from: Enum.find_value(from, & &1.words)
      }
    end
  end

  @doc "A line as one string, for an agent."
  @spec text(line()) :: String.t()
  def text(line) do
    why = if line.why, do: " Why: #{line.why}", else: ""
    from = if line.from, do: ", #{line.from}", else: ""

    "#{stop(line.sentence)}#{if why == "", do: "", else: stop(why)} " <>
      "(#{line.kind}, #{line.who}, #{DateTime.to_date(line.at)}#{from}) [[#{line.ref}]]"
  end

  @doc "A line for the list an agent starts with: shorter, with `project` where it is not plain."
  @spec brief(line(), String.t() | nil) :: String.t()
  def brief(line, project \\ nil) do
    why = if line.why, do: " Why: #{stop(line.why)}", else: ""
    about = [project, line.kind != "fact" && line.kind, line.who, DateTime.to_date(line.at)]

    "#{stop(line.sentence)}#{why} (#{about |> Enum.filter(& &1) |> Enum.join(", ")}) [[#{line.ref}]]"
  end

  @doc "decision, rule or trap, else fact."
  @spec type(Fact.t()) :: String.t()
  def type(%Fact{predicate: "agreement"}), do: "decision"
  def type(%Fact{predicate: "note", qualifiers: %{"role" => role}}) when role in @types, do: role
  def type(%Fact{}), do: "fact"

  # A sentence that was written as one reads as it is. An answer given on a
  # card before answers kept their question gets it here.
  defp sentence(%Fact{predicate: "agreement"} = fact, sources, _labels) do
    value = object(fact)
    question = Enum.find_value(sources, & &1.question)

    cond do
      question && not String.contains?(value, question) ->
        "#{question} #{value}"

      question || own_name?(fact.subject.name, value) ->
        value

      true ->
        "#{fact.subject.name}: #{value}"
    end
  end

  defp sentence(%Fact{predicate: "note", qualifiers: %{"role" => role}} = fact, _, _)
       when role in @types,
       do: object(fact)

  defp sentence(%Fact{predicate: "note"} = fact, _sources, _labels),
    do: "#{fact.subject.name}: #{object(fact)}"

  defp sentence(fact, _sources, labels) do
    label = labels[fact.predicate] || String.replace(fact.predicate, "_", " ")
    "#{fact.subject.name} #{label} #{object(fact)}"
  end

  # A decision named by its own words.
  defp own_name?(name, value),
    do: String.starts_with?(String.downcase(value), String.downcase(name))

  defp object(%Fact{object_node_id: nil, value_text: text}), do: text || ""
  defp object(%Fact{object_node: %{name: name}}), do: name

  defp superseded(names) when names in [nil, []], do: ""

  defp superseded(names) do
    words = Enum.map_join(names, ", ", fn {name, ref} -> "#{name} [[#{ref}]]" end)
    " (replaced by #{words})"
  end

  defp at(fact), do: fact.valid_from || fact.inserted_at

  defp who(fact, author) do
    name = author || "Ontic"

    if fact.review in [:confirmed, :corrected] and name != owner(),
      do: "#{name}, confirmed by #{owner()}",
      else: name
  end

  defp owner, do: Ontic.Identity.display_name()

  defp authors(ids) do
    changes =
      Repo.all(
        from f in Fact,
          join: r in "change_rows",
          on: r.table_name == "facts" and r.row_id == type(f.id, :string) and r.op == "INSERT",
          join: c in Ledger.Change,
          on: c.id == type(r.change_id, Ecto.UUID),
          where: f.id in ^ids,
          select: {f.id, c.actor_kind, c.actor_id}
      )

    names =
      for({_, :agent, id} <- changes, uniq: true, do: id)
      |> Map.new(fn id -> {id, with(%{name: name} <- Agents.get(id), do: name)} end)

    Map.new(changes, fn
      {id, :owner, _} -> {id, owner()}
      {id, :agent, agent} -> {id, names[agent] || "an agent"}
      {id, :backfill, _} -> {id, "collected by Ontic"}
      {id, _system, _} -> {id, "Ontic"}
    end)
  end

  defp sources(ids, scope) do
    rows =
      Repo.all(
        from fs in FactSource,
          join: s in subquery(Ontology.visible_sources(reader(scope))),
          on: s.id == fs.source_id,
          where: fs.fact_id in ^ids,
          order_by: [asc: fs.inserted_at],
          select: {fs.fact_id, map(s, [:kind, :locator, :title, :url])}
      )

    titles = thread_titles(for {_, s} <- rows, do: session(s))
    Enum.group_by(rows, &elem(&1, 0), fn {_, source} -> origin(source, titles) end)
  end

  # A work login that may read one personal project sees its sentences, and of
  # their sources and replacements only what is work.
  defp reader({:agent, domain}), do: domain
  defp reader({:agent, domain, _shared}), do: domain
  defp reader(:owner), do: :personal

  defp session(%{locator: %{"session_id" => id}}), do: id
  defp session(%{locator: %{"session" => id}}), do: id
  defp session(_source), do: nil

  defp thread_titles(ids) do
    ids = for id <- ids, is_binary(id), {:ok, id} <- [Ecto.UUID.cast(id)], uniq: true, do: id

    Repo.all(
      from s in Session,
        left_join: t in Thread,
        on: t.id == s.thread_id,
        where: s.id in ^ids,
        select: {s.id, coalesce(t.title, s.title)}
    )
    |> Map.new()
  end

  defp origin(source, titles) do
    question = source.kind == :manual && source.locator["question"]
    title = titles[session(source)]

    words =
      cond do
        question -> "on a decision card"
        title -> "in the thread #{inspect(title)}"
        source.kind in [:harness_turn, :archive_turn] -> "in a session"
        source.locator["thread"] -> "in a thread"
        source.kind == :manual -> "added by hand"
        true -> Enum.join(Enum.uniq(for t <- [source.title, source.url], t, do: t), " ")
      end

    %{question: question || nil, words: if(words != "", do: words)}
  end

  defp squish(text), do: text |> String.replace(~r/\s+/u, " ") |> String.trim()
  defp stop(text), do: if(text =~ ~r/[.!?]\z/u, do: text, else: text <> ".")
end
