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
  alias Ontic.Safety.Switches
  alias Ontic.Search.Words
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread

  @types ~w(decision rule trap)
  @longest 1_000
  @why_longest 200
  @recall_limit 8
  @words_max 10
  @hits 60

  @type line :: %{
          id: String.t(),
          ref: String.t(),
          kind: String.t(),
          sentence: String.t(),
          why: String.t() | nil,
          who: String.t(),
          at: DateTime.t(),
          from: String.t() | nil,
          confirmed?: boolean()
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
    actually again also anybody anyone anything currently d does doesn don exactly explain
    give go goes going got hey isn just know let ll look m may maybe mean might must need
    now ok okay please re really right s say show somebody someone something still sure t tell
    than thank thanks thing things think too ve want way well were won
  ))

  # What a name weighs, over the 0.5 of the rarest ordinary word.
  @name 0.7
  # The part of a question a sentence holds, by weight, to fit it.
  @fits 0.4
  @nearest 2

  @doc """
  The standing sentences for `question`, best first, at most `:limit`
  (#{@recall_limit}). `:as` is the reader's scope. With `:project` it reads that project
  and what is kept everywhere, without one all the scope allows.

  `{:fits, lines}` when a sentence holds enough of the question, words that
  nothing holds included, and an id in it is known. For a sentence
  that shares no name with it, a word that nothing holds weighs as much as a name. Else `{:near, lines}` with
  the nearest #{@nearest} at most.

  A word counts by how rare it is, and a name more than any other: a project's
  sentences are full of the name of what it is about. A word counts for less when only
  a near spelling or a source matches. What a person said and what was kept on
  purpose comes before the rest.
  """
  @spec recall(String.t(), keyword()) :: {:fits | :near, [line()]}
  def recall(question, opts) do
    scope = Keyword.fetch!(opts, :as)
    asked = cards(scope)
    everywhere? = Repo.exists?(from f in Fact, where: is_nil(f.project_id))

    words =
      question
      |> words(opts[:project])
      |> side_by_side(&weigh(&1, asked, everywhere?, scope, opts[:project]))

    ranked =
      for(%{facts: facts} = word <- words, fact <- facts, do: {fact, points(word, fact)})
      |> Enum.reject(fn {fact, _} -> Resolver.quiet?(fact) end)
      |> Enum.group_by(fn {fact, _} -> fact.id end)
      |> Enum.map(fn {_, [{fact, _} | _] = found} ->
        {Enum.sum_by(found, &elem(&1, 1)), fact}
      end)
      |> Enum.sort_by(fn {points, fact} ->
        {-points * worth(fact), -DateTime.to_unix(at(fact), :microsecond), fact.ref}
      end)

    fits? = fits(words)
    known? = not Enum.any?(words, &(&1.id? and Enum.empty?(&1.said)))

    if known? and Enum.any?(ranked, fits?),
      do: {:fits, ranked |> best(words, opts[:limit] || @recall_limit) |> lines(scope)},
      else:
        {:near,
         ranked
         |> Enum.take(min(opts[:limit] || @recall_limit, @nearest))
         |> Enum.map(&elem(&1, 1))
         |> lines(scope)}
  end

  # A sentence with a name of the question needs @fits of it. One that shares only ordinary
  # words needs more: there a word that no sentence holds counts as much as a name, or one
  # common word would be enough for a short question.
  defp fits(words) do
    whole = Enum.sum_by(words, & &1.weight)

    strict =
      Enum.sum_by(words, &if(Enum.empty?(&1.said), do: max(&1.weight, @name), else: &1.weight))

    named = for %{weight: @name, said: said} <- words, id <- said, into: MapSet.new(), do: id

    fn {points, fact} ->
      points >= @fits * if(fact.id in named, do: whole, else: strict)
    end
  end

  # Each word is a search of its own, so a few run at a time. Inside a transaction
  # another process would wait for the connection, or read outside of it.
  defp side_by_side(words, fun) do
    if Repo.in_transaction?() do
      Enum.map(words, fun)
    else
      words
      |> Task.async_stream(fun, max_concurrency: 4, timeout: :infinity)
      |> Enum.map(fn {:ok, word} -> word end)
    end
  end

  defp weigh(word, asked, everywhere?, scope, project) do
    {facts, count} = hits(word, asked, everywhere?, scope, project)

    said =
      for fact <- facts,
          says?(said(fact, asked, project), word),
          into: MapSet.new(),
          do: fact.id

    weight = weight(word, facts, count, asked, project)
    %{facts: facts, said: said, weight: weight, id?: id?(word)}
  end

  @doc "What to say about an answer of `recall/2` that does not fit, or nil."
  @spec note({:fits | :near, [line()]}) :: String.t() | nil
  def note({:fits, _lines}), do: nil
  def note({:near, []}), do: "Nothing is remembered about that. Try other words."

  def note({:near, _lines}),
    do: "Nothing that is remembered fits this question. The nearest share only some of its words."

  # Those near the best one, and the first for each rare word, so that a fact with
  # the one word that matters is not lost behind many with a name.
  defp best([{top, first} | _] = ranked, words, limit) do
    least = top * worth(first) * 0.4

    firsts =
      for %{weight: weight, said: said} <- words,
          weight > 0.35,
          {_, fact} <- [Enum.find(ranked, fn {_, fact} -> fact.id in said end)],
          into: MapSet.new([first.id]),
          do: fact.id

    {must, rest} =
      ranked
      |> Enum.with_index()
      |> Enum.filter(fn {{points, fact}, _} ->
        fact.id in firsts or points * worth(fact) >= least
      end)
      |> Enum.split_with(fn {{_, fact}, _} -> fact.id in firsts end)

    (must ++ rest)
    |> Enum.take(limit)
    |> Enum.sort_by(&elem(&1, 1))
    |> Enum.map(fn {{_, fact}, _} -> fact end)
  end

  defp points(word, fact), do: if(fact.id in word.said, do: word.weight, else: word.weight / 3)

  # The name of the project itself says nothing among its own sentences.
  defp words(question, project) do
    found =
      for [word] <- Regex.scan(~r/[\p{L}\p{N}][\p{L}\p{N}_.-]*[\p{L}\p{N}]|\p{N}/u, question),
          uniq: true,
          do: String.downcase(word)

    own = own_name(project, found)

    case Enum.reject(found, &(MapSet.member?(@empty_words, &1) or &1 in own)) do
      [] -> found
      words -> words
    end
    |> Enum.sort_by(&(-String.length(&1)))
    |> Enum.take(@words_max)
  end

  # The words of the project's name or slug, when the question has all of one.
  defp own_name(nil, _words), do: []

  defp own_name(project, words) do
    whole = for name <- name_words(project), Enum.all?(name, &(&1 in words)), do: name
    List.flatten([project.slug | whole])
  end

  defp name_words(project) do
    for name <- [project.slug, project.name],
        do: name |> String.downcase() |> String.split(~r/[^\p{L}\p{N}]+/u, trim: true)
  end

  defp hits(word, asked, everywhere?, scope, project) do
    %{facts: facts, more: more} =
      Ontology.search(word, [as: scope, limit: @hits, facts_only: true] ++ filter(project))

    everywhere =
      if project && everywhere?,
        do:
          Ontology.search(word, as: scope, limit: @hits, facts_only: true).facts
          |> Enum.filter(&(&1.project_id == nil)),
        else: []

    facts =
      Enum.uniq_by(facts ++ everywhere ++ answers(word, asked, scope, project), & &1.id)

    {facts, length(facts) + more.facts}
  end

  # An answer given on a card before answers kept their question has it only in
  # its source, where search does not look.
  defp cards(scope) do
    Repo.all(
      from fs in FactSource,
        join: s in subquery(Ontology.visible_sources(reader(scope))),
        on: s.id == fs.source_id,
        where: s.kind == :manual,
        select: {fs.fact_id, s.locator}
    )
    |> Enum.filter(fn {_, locator} -> is_binary(locator["question"]) end)
    |> Map.new(fn {id, locator} -> {id, locator["question"]} end)
  end

  defp answers(word, asked, scope, project) do
    case for {id, question} <- asked, says?(question, word), do: id do
      [] -> []
      ids -> Ontology.search("", [as: scope, ids: ids, limit: @hits] ++ filter(project)).facts
    end
  end

  defp filter(nil), do: []
  defp filter(%Project{id: id}), do: [project_id: id]

  # Within one project the name of its own node, before each of its notes, is left out.
  defp said(%{subject: %{kind_key: "project"}} = fact, asked, %Project{}),
    do: "#{object(fact)} #{aliases(object_node(fact))} #{asked[fact.id]}"

  defp said(fact, asked, project) do
    subject = "#{fact.subject.name} #{aliases(fact.subject)}. "
    subject <> said(%{fact | subject: %{kind_key: "project"}}, asked, project || %Project{})
  end

  defp aliases(nil), do: ""
  defp aliases(node), do: Enum.join(node.alias_keys || [], " ")

  # As a word or the start of one, in the plural or not.
  defp says?(text, word) do
    one = if String.length(word) > 4, do: String.trim_trailing(word, "s"), else: word
    Words.match(text, one) != nil
  end

  # Letters and a digit, as in a ticket's or a version's.
  defp id?(word), do: word =~ ~r/\p{L}/u and word =~ ~r/\p{N}/u

  defp weight(word, facts, count, asked, project) do
    if word =~ ~r/.\p{N}|\p{N}./u or name?(word, facts, asked, project),
      do: @name,
      else: 1 / :math.log2(max(count, 1) + 3)
  end

  # The sentences say what is a name, however the question is typed: a person, a
  # repo or another thing goes by that word, or most write it with a capital letter
  # inside a line, after a word or a comma. A capital at the start of a line, a
  # sentence or a decision's title proves nothing, and one in capitals only is a
  # short form. The name of the project that is read, or of any when all are, is no
  # name here, since most of its facts have it.
  defp name?(word, facts, asked, project) do
    nodes = for fact <- facts, node <- [fact.subject, object_node(fact)], node, do: node
    named = for node <- nodes, String.downcase(node.name) == word, do: node.kind_key

    own? = if project, do: word in List.flatten(name_words(project)), else: "project" in named

    not own? and
      (Enum.any?(named, &(&1 != "decision")) or mostly_capital?(word, facts, asked))
  end

  defp object_node(%Fact{object_node_id: nil}), do: nil
  defp object_node(%Fact{object_node: node}), do: node

  defp mostly_capital?(word, facts, asked) do
    inside =
      Regex.compile!("[\\p{L}\\p{N},;)][ \\t]+(#{Regex.escape(word)})(?![\\p{L}\\p{N}])", "iu")

    {capital, small} =
      for(
        fact <- facts,
        text <- [object(fact), asked[fact.id] || ""],
        [_, found] <- Regex.scan(inside, text),
        do: found
      )
      |> Enum.reject(&(&1 == String.upcase(&1)))
      |> Enum.split_with(&(&1 =~ ~r/\A\p{Lu}/u))

    length(capital) > length(small)
  end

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
        id: fact.id,
        ref: fact.ref,
        kind: type(fact),
        sentence: sentence(fact, from, labels) <> superseded(replaced[fact.subject_id]),
        why: fact.qualifiers["note"],
        who: who(fact, authors[fact.id]),
        at: at(fact),
        from: Enum.find_value(from, & &1.words),
        confirmed?: fact.review in [:confirmed, :corrected]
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
    name = author || fact.written_by || "Ontic"
    sure? = fact.review in [:confirmed, :corrected]

    cond do
      # The owner wrote it on a linked machine, whose facts wait for their review here.
      name == owner() and author == nil and not sure? and not Switches.on?(:linked_facts) ->
        "#{name} on a linked machine, unconfirmed"

      name == owner() ->
        name

      sure? ->
        "#{name}, confirmed by #{owner()}"

      fact.agent_changed ->
        "#{name}, replacing what #{owner()} confirmed"

      true ->
        name
    end
  end

  defp owner, do: Ontic.Identity.display_name()

  @doc "Who wrote each fact on this machine, by the fact's id."
  @spec authors([String.t()]) :: %{String.t() => String.t()}
  def authors(ids), do: Map.new(writers(ids), fn {id, {_kind, name}} -> {id, name} end)

  @doc "The ledger's actor kind and the name of who wrote each fact on this machine, by its id."
  @spec writers([String.t()]) :: %{String.t() => {atom(), String.t()}}
  def writers(ids) do
    # SQLite takes only so many values in one query. The ledger is asked by the ids alone: joined
    # to the facts, Postgres with old statistics compared each fact with each row of the ledger.
    changes =
      for some <- Enum.chunk_every(ids, 10_000),
          change <-
            Repo.all(
              from r in "change_rows",
                join: c in Ledger.Change,
                on: c.id == type(r.change_id, Ecto.UUID),
                where: r.table_name == "facts" and r.op == "INSERT" and r.row_id in ^some,
                select: {r.row_id, c.actor_kind, c.actor_id}
            ),
          do: change

    names =
      for({_, :agent, id} <- changes, uniq: true, do: id)
      |> Map.new(fn id -> {id, with(%{name: name} <- Agents.get(id), do: name)} end)

    Map.new(changes, fn
      {id, :owner, _} -> {id, {:owner, owner()}}
      {id, :agent, agent} -> {id, {:agent, names[agent] || "an agent"}}
      {id, :backfill, _} -> {id, {:backfill, "collected by Ontic"}}
      {id, :remote_agent, agent} -> {id, {:remote_agent, Ledger.Change.remote_agent(agent)}}
      {id, :system, _} -> {id, {:system, "Ontic"}}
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
