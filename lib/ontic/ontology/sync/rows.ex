defmodule Ontic.Ontology.Sync.Rows do
  @moduledoc """
  Reads facts as the states that `Ontic.Ontology.Sync.Merge` works on, and turns them into
  the JSON maps that travel and back.

  A state names nothing that only one machine knows. A node goes by its kind, name and
  domain, and the project's own node by the word `project`. A source goes by its kind and
  locator, and one that lives on a machine (a session's turn, an archive, an upload) names
  that machine in its locator. A link to a fact that is not here yet is read from
  `fact_sync_waiting`, so a fact shows the same mark before and after the other one comes.
  """
  import Ecto.Query

  alias Ontic.{Instances, Repo}
  alias Ontic.Ontology.{Conflict, Derivation, Fact, FactSource, Node, Qualifiers, Ref, Source}
  alias Ontic.Ontology.Sync.{Held, Landed, Merge, Said, Vocabulary, Waiting}
  alias Ontic.Projects.Project

  # SQLite takes 32,766 bind parameters a statement.
  @portion 5_000

  # What the database holds, with room to count on.
  @max_rev 1_000_000_000_000

  # Sources that only the machine they lie on can open.
  @local ~w(harness_turn archive_turn upload)

  @doc "The mark of every fact of `project` that may leave, by id."
  @spec marks(Project.t()) :: %{String.t() => String.t()}
  def marks(%Project{} = project) do
    held = Map.new(Repo.all(from h in Held.known(), select: {h.fact_id, h.mark}))

    for {id, state} <- project |> leaving() |> Repo.all() |> states(:project, project.id),
        mark = Merge.mark(state),
        held[id] != mark,
        into: %{},
        do: {id, mark}
  end

  @doc "The states of these facts, by id, whatever project they are in."
  @spec states([String.t()]) :: %{String.t() => Merge.state()}
  def states(ids) do
    for part <- Enum.chunk_every(ids, @portion),
        found <- Repo.all(from f in Fact, where: f.id in ^part) |> states(:ids, part),
        into: %{},
        do: found
  end

  @doc """
  The rows to send for those of `ids` that `project` holds, each with its state, and how
  many name a node of another domain.
  """
  @spec outgoing(Project.t(), [String.t()]) :: {[{map(), Merge.state()}], non_neg_integer()}
  def outgoing(%Project{} = project, ids) do
    mine = from f in Fact, where: f.project_id == ^project.id and f.id in ^ids
    facts = Repo.all(mine)
    leave = MapSet.new(Repo.all(from f in leaving(project), where: f.id in ^ids, select: f.id))
    {going, staying} = Enum.split_with(facts, &(&1.id in leave))

    states = states(going, :ids, Enum.map(going, & &1.id))
    {named, nodes} = nodes(going)
    landed = landed(going)
    names = other_names(Map.values(nodes))
    authors = Ontic.Memory.authors(Enum.map(going, & &1.id))

    kinds =
      Vocabulary.definitions(
        for({_id, node} <- nodes, do: node.kind_key),
        Enum.map(going, & &1.predicate)
      )

    rows =
      for fact <- going do
        state = states[fact.id]

        {%{
           "id" => fact.id,
           "ref" => fact.ref,
           "mark" => Merge.mark(state),
           "at" => state.at,
           "updated_at" => time(fact.updated_at),
           "by" => fact.written_by || authors[fact.id],
           "predicate" => fact.predicate,
           "subject" => node(nodes[fact.subject_id], project, names),
           "object" => fact.object_node_id && node(nodes[fact.object_node_id], project, names),
           "was" => was(fact, landed, named, nodes),
           "value" => fact.value,
           "kinds" => kinds(fact, nodes, kinds),
           "corrected_from" => state.corrected_from,
           "life" => state.life,
           "review" => state.review,
           "sources" => Map.values(state.sources),
           "premises" => for({id, premise} <- state.premises, do: Map.put(premise, "id", id)),
           "beside" => Map.keys(state.beside)
         }
         |> Jason.encode!()
         |> Jason.decode!(), state}
      end

    {rows, length(staying)}
  end

  # The key of a source that is the same on every machine: its kind and its locator, and for
  # one that lies on a machine that machine's name.
  defp source_key(kind, %{"machine" => machine} = locator) when kind in @local,
    do: key(kind, machine, Source.locator_key(Map.delete(locator, "machine")))

  defp source_key(kind, locator), do: key(kind, nil, Source.locator_key(locator))

  defp key(kind, machine, locator_key), do: "#{kind} #{machine} #{locator_key}"

  @doc "A locator that came with a fact, as this machine keeps it."
  @spec keep(String.t(), map()) :: map()
  def keep(kind, %{"machine" => machine} = locator) when kind in @local,
    do: if(machine == Instances.name(), do: Map.delete(locator, "machine"), else: locator)

  def keep(_kind, locator), do: locator

  ## Reading

  # The facts of the project whose nodes are of its domain.
  defp leaving(%Project{id: id, domain: domain}) do
    from f in Fact,
      join: s in assoc(f, :subject),
      left_join: o in assoc(f, :object_node),
      where: f.project_id == ^id and s.domain == ^domain and (is_nil(o.id) or o.domain == ^domain)
  end

  defp states(facts, by, key) do
    sources = grouped(sources(by, key))
    premises = grouped(premises(by, key))
    beside = by |> beside(key) |> Enum.flat_map(fn {a, b} -> [{a, b}, {b, a}] end) |> grouped()
    waiting = grouped(waiting(by, key))
    twins = MapSet.new(corrected_twins(by, key))
    said = Map.new(said(by, key))
    name = Instances.name()

    Map.new(facts, fn fact ->
      wait = Map.get(waiting, fact.id, [])
      due = fn link -> for %{link: ^link} = row <- wait, do: row end

      replaced_by =
        fact.replaced_by_id ||
          Enum.find_value(due.("replaced_by"), &(&1.life_rev == fact.life_rev && &1.target_id))

      here = %{
        life: %{
          rev: fact.life_rev,
          ended: fact.status == :replaced,
          retired_at: time(fact.retired_at),
          end_reason: fact.end_reason && to_string(fact.end_reason),
          valid_from: time(fact.valid_from),
          valid_to: time(fact.valid_to),
          replaced_by: replaced_by,
          qualifiers: fact.qualifiers || %{}
        },
        review: %{
          rev: fact.review_rev,
          state: to_string(fact.review),
          agent_changed: fact.agent_changed
        }
      }

      {fact.id,
       %{
         id: fact.id,
         at: time(fact.inserted_at),
         corrected_from:
           fact.corrected_from_id || Enum.find_value(due.("corrected_from"), & &1.target_id),
         twin_corrected: fact.id in twins,
         here: here,
         life: here.life,
         review: here.review,
         sources: sources |> Map.get(fact.id, []) |> Map.new(&source(&1, name)),
         premises:
           Map.new(Map.get(premises, fact.id, []) ++ due.("premise"), fn row ->
             {row.target_id,
              %{settled_at: time(row.settled_at), retired_at: time(row.retired_at)}}
           end),
         beside:
           Map.new(
             Map.get(beside, fact.id, []) ++ Enum.map(due.("beside"), & &1.target_id),
             &{&1, true}
           )
       }
       |> Said.over(said[fact.id])}
    end)
  end

  # The stored key serves as it is, but for a source of another machine.
  defp source(row, here) do
    kind = to_string(row.kind)

    {key, locator} =
      cond do
        kind not in @local -> {key(kind, nil, row.locator_key), row.locator}
        is_map_key(row.locator, "machine") -> {source_key(kind, row.locator), row.locator}
        true -> {key(kind, here, row.locator_key), Map.put(row.locator, "machine", here)}
      end

    {key,
     %{
       "kind" => kind,
       "locator" => locator,
       "url" => row.url,
       "title" => row.title,
       "observed_at" => time(row.observed_at),
       "excerpt" => row.excerpt
     }}
  end

  defp sources(by, key) do
    from(fs in FactSource,
      as: :link,
      join: s in Source,
      on: s.id == fs.source_id,
      select:
        {fs.fact_id,
         %{
           kind: s.kind,
           locator: s.locator,
           locator_key: s.locator_key,
           url: s.url,
           title: s.title,
           observed_at: s.observed_at,
           excerpt: fs.excerpt
         }}
    )
    |> of(by, key, :fact_id)
    |> Repo.all()
  end

  defp premises(by, key) do
    from(d in Derivation,
      as: :link,
      select:
        {d.derived_fact_id,
         %{target_id: d.premise_fact_id, settled_at: d.settled_at, retired_at: d.retired_at}}
    )
    |> of(by, key, :derived_fact_id)
    |> Repo.all()
  end

  defp beside(by, key) do
    query =
      from c in Conflict,
        where: c.resolution == :kept_both,
        select: {c.fact_a_id, c.fact_b_id}

    case by do
      :project ->
        Repo.all(
          from c in query, join: f in Fact, on: f.id == c.fact_a_id, where: f.project_id == ^key
        )

      :ids ->
        Repo.all(from c in query, where: c.fact_a_id in ^key or c.fact_b_id in ^key)
    end
  end

  # The facts that another one was merged into which was corrected from a third.
  defp corrected_twins(by, key) do
    query =
      from t in Fact,
        where: t.end_reason == :merged and not is_nil(t.corrected_from_id),
        select: t.replaced_by_id

    Repo.all(
      if by == :project,
        do: where(query, [t], t.project_id == ^key),
        else: where(query, [t], t.replaced_by_id in ^key)
    )
  end

  defp waiting(by, key) do
    from(w in Waiting, as: :link, select: {w.fact_id, w})
    |> of(by, key, :fact_id)
    |> Repo.all()
  end

  defp said(by, key) do
    from(s in Said, as: :link, select: {s.fact_id, s})
    |> of(by, key, :fact_id)
    |> Repo.all()
  end

  defp of(query, :project, id, column) do
    from [link: l] in query,
      join: f in Fact,
      on: f.id == field(l, ^column),
      where: f.project_id == ^id
  end

  defp of(query, :ids, ids, column),
    do: from([link: l] in query, where: field(l, ^column) in ^ids)

  defp grouped(pairs), do: Enum.group_by(pairs, &elem(&1, 0), &elem(&1, 1))

  # The names a fact was written with, where it goes under the name of another thing. Only so
  # does it find its own thing again on each machine when the two are taken apart. An earlier
  # release does not read it.
  defp was(fact, landed, named, nodes) do
    for {side, id} <- [{"subject", fact.subject_id}, {"object", fact.object_node_id}],
        %Node{kind_key: kind} = node when kind != "decision" <- [named[id]],
        name =
          landed[{fact.id, side}] ||
            (nodes[id].id != id && %{"kind" => kind, "name" => node.name}),
        into: %{},
        do: {side, name}
  end

  defp landed(facts) do
    ids = Enum.map(facts, & &1.id)

    for l <- Repo.all(from l in Landed, where: l.fact_id in ^ids),
        into: %{},
        do: {{l.fact_id, l.side}, %{"kind" => l.kind_key, "name" => l.name}}
  end

  # Each node by the id a fact names, as it is and as the one it was merged into.
  defp nodes(facts) do
    ids = facts |> Enum.flat_map(&[&1.subject_id, &1.object_node_id]) |> Enum.uniq()

    found =
      Map.new(Repo.all(from n in Node, where: n.id in ^Enum.reject(ids, &is_nil/1)), &{&1.id, &1})

    {found, survivors(found, found, 20)}
  end

  defp survivors(named, _all, 0), do: named

  defp survivors(named, all, left) do
    case for {_id, %{merged_into_id: into}} <- named, into, uniq: true, do: into do
      [] ->
        named

      ids ->
        all = Map.merge(all, Map.new(Repo.all(from n in Node, where: n.id in ^ids), &{&1.id, &1}))

        named
        |> Map.new(fn {id, node} ->
          {id, (node.merged_into_id && all[node.merged_into_id]) || node}
        end)
        |> survivors(all, left - 1)
    end
  end

  # The definitions this fact needs that not every machine has.
  defp kinds(fact, nodes, kinds) do
    ends = for id <- [fact.subject_id, fact.object_node_id], id, do: {:node, nodes[id].kind_key}

    for key <- Enum.uniq([{:link, fact.predicate} | ends]),
        definition = kinds[key],
        do: definition
  end

  # The other names of each node that are its own, by its id, and those of them that nothing else
  # of its kind goes by here. Only the free ones may lead another machine to a node of its own. A
  # name that came with a merge travels with that merge, as it goes again with a take back.
  defp other_names(nodes) do
    case Enum.filter(nodes, &(&1.aliases != [])) do
      [] ->
        %{}

      named ->
        kinds = named |> Enum.map(& &1.kind_key) |> Enum.uniq()

        taken =
          Repo.all(
            from n in Node,
              where: n.kind_key in ^kinds and is_nil(n.retired_at),
              select: {n.id, n.kind_key, n.domain, n.name_key, n.alias_keys}
          )
          |> Enum.flat_map(fn {id, kind, domain, name, aliases} ->
            for key <- Enum.uniq([name | aliases]), do: {{kind, domain, key}, id}
          end)
          |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

        merged =
          MapSet.new(
            Repo.all(
              from n in Node,
                where: n.kind_key in ^kinds and not is_nil(n.merged_into_id),
                select: {n.kind_key, n.domain, n.name_key}
            )
          )

        Map.new(named, fn node ->
          key = &{node.kind_key, node.domain, Node.normalize(&1)}
          own = Enum.reject(node.aliases, &(key.(&1) in merged))
          free = Enum.filter(own, &(Map.get(taken, key.(&1), []) -- [node.id] == []))
          {node.id, %{aliases: own, free: free}}
        end)
    end
  end

  defp node(%Node{id: id}, %Project{node_id: id}, _names), do: "project"

  defp node(%Node{} = node, project, names) do
    names = Map.get(names, node.id, %{aliases: [], free: []})

    %{
      "kind" => node.kind_key,
      "name" => node.name,
      "aliases" => names.aliases,
      "free" => names.free,
      "domain" => to_string(node.domain),
      "own" => node.project_id == project.id,
      "retired" => node.retired_at != nil
    }
  end

  ## Parsing

  @doc """
  A row as it came, checked: `{:ok, row}` with `state` and the parts that never change, or
  `{:error, reason}`.
  """
  @spec parse(term(), Project.t()) :: {:ok, map()} | {:error, String.t()}
  def parse(row, project) do
    with %{} <- row,
         {:ok, id} <- Ontic.UUID.cast_text(row["id"]),
         true <- Ref.valid?(row["ref"]),
         {:ok, at} <- stamp(row["at"], :required),
         {:ok, updated_at} <- stamp(row["updated_at"], :required),
         true <- is_binary(row["predicate"]),
         {:ok, corrected_from} <- id_or_nil(row["corrected_from"]),
         {:ok, subject} when subject != nil <- parse_node(row["subject"], project),
         {:ok, object} <- parse_node(row["object"], project),
         {:ok, was} <- parse_was(row["was"] || %{}),
         true <- is_nil(object) != is_nil(row["value"]),
         {:ok, life} <- parse_life(row["life"]),
         {:ok, review} <- parse_review(row["review"]),
         {:ok, sources} <- each(row["sources"], &parse_source/1),
         {:ok, premises} <- each(row["premises"], &parse_premise(&1, id)),
         {:ok, beside} <- each(row["beside"], &parse_beside(&1, id)) do
      {:ok,
       %{
         ref: row["ref"],
         predicate: row["predicate"],
         subject: subject,
         object: object,
         was: was,
         value: row["value"],
         by: if(is_binary(row["by"]), do: String.slice(row["by"], 0, 200)),
         updated_at: updated_at,
         state: %{
           id: id,
           at: at,
           corrected_from: corrected_from,
           twin_corrected: false,
           life: life,
           review: review,
           sources: sources,
           premises: premises,
           beside: beside
         }
       }}
    else
      {:error, :domain} -> {:error, "domain"}
      _ -> {:error, "invalid"}
    end
  end

  @doc "A time as it is stored, from the text a state holds."
  @spec at(String.t() | nil) :: DateTime.t() | nil
  def at(nil), do: nil

  def at(text) do
    {:ok, at, 0} = DateTime.from_iso8601(text)
    at
  end

  defp parse_node(nil, _project), do: {:ok, nil}
  defp parse_node("project", %Project{node_id: id}) when is_binary(id), do: {:ok, :project}

  defp parse_node(%{"kind" => kind, "name" => name, "domain" => domain} = node, project)
       when is_binary(kind) and is_binary(name) and kind != "" do
    aliases = node["aliases"] || []
    # An earlier release does not say which of them are free, so none leads to a node here.
    free = node["free"] || []

    cond do
      domain != to_string(project.domain) ->
        {:error, :domain}

      Node.normalize(name) == "" ->
        :error

      not (is_list(aliases) and is_list(free) and Enum.all?(aliases ++ free, &is_binary/1)) ->
        :error

      true ->
        {:ok,
         %{
           kind: kind,
           name: name,
           aliases: aliases,
           free: free,
           own: node["own"] == true,
           retired: node["retired"] == true
         }}
    end
  end

  defp parse_node(_node, _project), do: :error

  defp parse_was(%{} = was) do
    names =
      for side <- ~w(subject object), name = was[side], do: {side, name}

    if Enum.all?(names, fn {_side, name} ->
         match?(%{"kind" => <<_, _::binary>>, "name" => <<_, _::binary>>}, name) and
           name["kind"] != "decision" and Node.normalize(name["name"]) != ""
       end) do
      {:ok,
       Map.new(names, fn {side, %{"kind" => kind, "name" => name}} ->
         {side, %{kind: kind, name: name, aliases: [], free: [], own: false, retired: false}}
       end)}
    else
      :error
    end
  end

  defp parse_was(_was), do: :error

  defp parse_life(%{"rev" => rev, "ended" => ended} = life)
       when is_integer(rev) and rev in 1..@max_rev and is_boolean(ended) do
    with {:ok, retired_at} <- stamp(life["retired_at"]),
         {:ok, valid_from} <- stamp(life["valid_from"]),
         {:ok, valid_to} <- stamp(life["valid_to"]),
         true <- valid_from == nil or valid_to == nil or valid_from <= valid_to,
         {:ok, replaced_by} <- id_or_nil(life["replaced_by"]),
         true <- life["end_reason"] in [nil | Enum.map(Fact.end_reasons(), &to_string/1)],
         {:ok, qualifiers} <- Qualifiers.cast(life["qualifiers"]) do
      {:ok,
       %{
         rev: rev,
         ended: ended,
         retired_at: retired_at,
         end_reason: life["end_reason"],
         valid_from: valid_from,
         valid_to: valid_to,
         replaced_by: replaced_by,
         qualifiers: qualifiers
       }}
    end
  end

  defp parse_life(_life), do: :error

  defp parse_review(%{"rev" => rev, "state" => state, "agent_changed" => changed})
       when is_integer(rev) and rev in 1..@max_rev and is_boolean(changed) and
              state in ~w(unreviewed confirmed corrected overridden),
       do: {:ok, %{rev: rev, state: state, agent_changed: changed}}

  defp parse_review(_review), do: :error

  defp parse_source(%{"kind" => kind, "locator" => %{} = locator} = source) do
    with true <- kind in Enum.map(Source.kinds(), &to_string/1),
         {:ok, observed_at} <- stamp(source["observed_at"]),
         true <- Enum.all?(~w(url title excerpt), &(is_nil(source[&1]) or is_binary(source[&1]))) do
      {:ok,
       {source_key(kind, locator),
        %{
          "kind" => kind,
          "locator" => locator,
          "url" => source["url"],
          "title" => source["title"],
          "observed_at" => observed_at,
          "excerpt" => FactSource.cap(source["excerpt"])
        }}}
    end
  end

  defp parse_source(_source), do: :error

  defp parse_premise(%{"id" => id} = premise, fact_id) when id != fact_id do
    with {:ok, id} <- Ontic.UUID.cast_text(id),
         {:ok, settled_at} <- stamp(premise["settled_at"]),
         {:ok, retired_at} <- stamp(premise["retired_at"]),
         do: {:ok, {id, %{settled_at: settled_at, retired_at: retired_at}}}
  end

  defp parse_premise(_premise, _fact_id), do: :error

  defp parse_beside(id, fact_id) when id != fact_id,
    do: with({:ok, id} <- Ontic.UUID.cast_text(id), do: {:ok, {id, true}})

  defp parse_beside(_id, _fact_id), do: :error

  defp each(list, parse) when is_list(list) do
    Enum.reduce_while(list, {:ok, %{}}, fn item, {:ok, found} ->
      case parse.(item) do
        {:ok, {key, value}} -> {:cont, {:ok, Map.put(found, key, value)}}
        _invalid -> {:halt, :error}
      end
    end)
  end

  defp each(_other, _parse), do: :error

  defp id_or_nil(nil), do: {:ok, nil}
  defp id_or_nil(id), do: Ontic.UUID.cast_text(id)

  # Times travel with six digits in UTC, so equal times are equal texts.
  defp stamp(text, need \\ nil)
  defp stamp(nil, nil), do: {:ok, nil}

  defp stamp(text, _need) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> {:ok, time(at)}
      _invalid -> :error
    end
  end

  defp stamp(_text, _need), do: :error

  defp time(nil), do: nil

  defp time(%DateTime{microsecond: {us, _}} = at),
    do: DateTime.to_iso8601(%{at | microsecond: {us, 6}})
end
