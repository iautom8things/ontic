defmodule Ontic.Backfill.Merge do
  @moduledoc """
  Turns a run's candidates into facts (ontic.backfill.merge_world_time_order,
  merge_folds_equal_values, merge_conflicts_same_time_only, merge_upserts).
  Extractors only propose; this is the one place a backfill run commits
  facts, every write a ledger change whose actor kind is backfill
  (ontic.decision.extractors_propose). It writes through
  `Ontic.Ontology.create_node/2`, `assert/3` and `replace/5`, so the
  ontology's rules hold here too: the advisory lock on (subject,
  predicate), one node per kind and normalized name, sources stored once per
  kind and locator, and one standing fact per subject, predicate and object.
  A Slack source takes its channel's name from the run's approved list as its
  title (ontic.backfill.slack_sources_titled).

  One merge of a run runs at a time: a pass holds this VM's lock on
  the run, so a second pass of the same run waits for the first and then
  reads only what is still pending.

  The merge reads the pending candidates of the run's finished chunks, each
  chunk's last attempt only, and works per (subject, predicate):

    1. A predicate that is not an approved link kind writes no fact; its
       candidates are skipped with a note. A value that cannot be placed (a
       node link with no object_kind, or no world time at all) is skipped
       with a note on its own, and the rest of its (subject, predicate)
       goes on.
    2. The subject resolves to the node of its kind and normalized name,
       created when none exists. A close name by trigram similarity gets its
       own node and joins the near-match review list; nothing merges nodes
       here (`Ontic.Backfill.Consolidate` only proposes). A node resolves
       only within the run's domain (ontic.backfill.merge_stays_in_domain):
       a name that matches a node a session of that domain cannot read, a
       personal node for a work run, skips its candidates with a note
       instead of writing a fact work sessions could never read.
    3. Values fold. Values equal after normalizing case and runs of
       whitespace are one value, and so are values the extractor declared
       equivalent; for a link kind that points at a node, only names of one
       object kind fold. A folded value cites every source of every
       candidate in it and keeps the earliest world time. A standing fact
       that already holds one of the folded values takes the rest as
       sources; a link holds a name when its node has that kind and name,
       and a value names its node only once no fact holds it, so a name
       declared equivalent to one a fact links to makes no node. A fact a
       session of the run's domain cannot read takes nothing: its
       candidates skip with a note, as in step 2.
    4. A candidate's world time is its own valid_from, else its source's
       observed_at. `candidates.propose` refuses a candidate with neither,
       so no value lands at the merge's own time ahead of dated ones.
    5. For a link kind of cardinality many, every value stands side by side,
       and a value only a fact ended by hand holds stands again as its own.
       For cardinality one, values land in world-time order: a later value
       replaces the current one, which keeps its row with valid_to set; an
       older value arriving after a newer one lands already replaced by it;
       two different values at the same world time open one conflict.
       A fact written from a message an agent sent for a person says so in
       its note qualifier. That changes nothing else: the candidate folds,
       replaces or conflicts like any other.
    6. Each committed candidate records the fact it landed in, so a second
       merge over the same candidates writes nothing. A candidate is marked
       merged only after its sources are cited on that fact.

  Across passes the merge commits what one pass over every candidate would
  (ontic.backfill.merge_world_time_order). For a single-valued link kind a
  value's run of candidates is an episode: a value that comes back after
  another (review, done, review) is a new episode, so Sam, Ana, Sam reads
  three facts with the last Sam current, in one pass and in three. A value
  folds into a fact holding it when no other value starts strictly between
  its time and the fact's start: it gains the candidates' sources, and an
  earlier world time moves the fact's start back to it. When a later value
  lands inside an earlier fact's episode, the candidates that fact took from
  after the new start are placed again as their own episode. A value
  the owner retracted is skipped unless its source is newer than the
  retraction (ontic.backfill.merge_skips_retracted). A many-valued value
  folds into the standing fact that holds it. A start moves only on an unreviewed fact outside
  an open conflict that no agent's change made; the owner's reviewed facts, and
  the facts that replaced them, stay as they are. A value later than every
  standing value replaces all of them in one change, so a later value ends
  a conflict's values too and a refused write leaves none of them
  replaced. An older value lands replaced by the earliest
  standing value after it, as `Ontic.Ontology.replace/5` places it. Then
  the merge orders the single-valued (subject, predicate) by world time:
  the values at one time end where the next time's values start, reading
  replaced by the first of them, and the values at the latest time stand.
  Two or more values there disagree, as one pass's same-time rule has
  them: one conflict opens for each two that no open conflict names and
  the owner did not keep both of. Facts in an open conflict, a conflict's
  loser and a fact the owner overrode keep their state, and the merge never
  turns a fact the owner confirmed or corrected from current to replaced. When
  ordering ends an agent's change to a fact they reviewed, its agent_changed
  item settles in the same change.

  Each pass first cites any source an earlier pass marked merged without
  citing it, and `placed/1` lists only candidates whose fact cites their
  source, so the digest counts only what was placed.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Ledger, Ontology, Repo, Sources}
  alias Ontic.Backfill.{Candidate, Chunk, Run}
  alias Ontic.Ontology.{Conflict, Fact, FactSource, LinkKind, Node, Numbered, Source}
  alias Ontic.Projects.Project

  defp retracted_note_text,
    do:
      "#{Ontic.Identity.display_name()} retracted this value, and no source after the retraction says it again"

  @put_away_note "what this subject had under this predicate was put away, so Ontic does not collect it again"

  @doc """
  Merges the run's pending candidates. Returns `{:ok, stats}` with the ids
  of the facts it wrote to and counts of what happened.
  """
  @spec run(Run.t()) :: {:ok, map()}
  def run(%Run{} = run) do
    actor = {:backfill, run.id}

    scope =
      {:agent, Repo.one!(from p in Project, where: p.id == ^run.project_id, select: p.domain)}

    titles = titles(run)

    stats =
      locked(run, fn ->
        stats = recover(actor, run, titles, new_stats())
        pending = pending(run)
        # Per-run lookups that no write of the pass changes, read once.
        # Standing facts are read per slot, under its lock.
        link_kinds = link_kinds(pending)

        pending
        |> Enum.group_by(&{&1.subject_kind, Node.normalize(&1.subject), &1.predicate})
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.reduce(stats, fn {_key, [first | _] = candidates}, stats ->
          link_kind = link_kind(link_kinds, first.predicate)
          merge_group({actor, run, scope}, candidates, link_kind, titles, stats)
        end)
      end)

    {:ok, stats}
  end

  # The lock spans the pass's many ledger changes, and goes when its process ends.
  defp locked(%Run{id: id}, fun),
    do: Repo.with_vm_lock("backfill_merge:" <> id, fun)

  @doc "The candidates a merge of `run` would read: pending, from finished chunks' last attempts."
  @spec pending(Run.t()) :: [Candidate.t()]
  def pending(%Run{} = run),
    do: Repo.all(from c in pending_query(run), order_by: [asc: c.inserted_at])

  @doc "Whether a merge of `run` has candidates to read."
  @spec pending?(Run.t()) :: boolean()
  def pending?(%Run{} = run), do: Repo.exists?(pending_query(run))

  defp pending_query(%Run{id: run_id}) do
    from c in Candidate,
      join: k in Chunk,
      on: k.id == c.chunk_id,
      where:
        c.run_id == ^run_id and c.status == :pending and k.status == :done and
          c.attempt == k.attempts
  end

  @doc """
  What the merge placed: the run's merged candidates, from its chunks' last
  attempts, whose fact cites their source, each with its chunk's source.
  """
  @spec placed(Run.t()) :: [{Candidate.t(), atom()}]
  def placed(%Run{} = run), do: run |> merged() |> elem(0)

  # The run's merged candidates, split by whether the fact each landed in
  # cites its source: {placed, dropped}.
  defp merged(%Run{id: run_id}) do
    rows =
      Repo.all(
        from c in Candidate,
          join: k in Chunk,
          on: k.id == c.chunk_id,
          where:
            c.run_id == ^run_id and c.status == :merged and not is_nil(c.fact_id) and
              c.attempt == k.attempts,
          select: {c, k.source}
      )

    fact_ids = rows |> Enum.map(fn {c, _source} -> c.fact_id end) |> Enum.uniq()

    cited =
      Repo.all(
        from fs in FactSource,
          join: s in Source,
          on: s.id == fs.source_id,
          where: fs.fact_id in ^fact_ids,
          select: {fs.fact_id, s.kind, s.locator_key}
      )
      |> MapSet.new()

    Enum.split_with(rows, fn {c, _source} ->
      MapSet.member?(cited, {c.fact_id, c.source_kind, Source.locator_key(c.locator)})
    end)
  end

  # Cites each source an earlier pass marked merged without citing it on
  # the candidate's fact.
  defp recover(actor, run, titles, stats) do
    {_placed, dropped} = merged(run)

    dropped
    |> Enum.group_by(fn {c, _source} -> c.fact_id end, fn {c, _source} -> source(c, titles) end)
    |> Enum.reduce(stats, fn {fact_id, specs}, stats ->
      {:ok, _} = cite(actor, Repo.get!(Fact, fact_id), specs)
      %{stats | recovered: stats.recovered + length(specs)}
    end)
  end

  defp new_stats do
    %{
      fact_ids: MapSet.new(),
      created: 0,
      merged: 0,
      replaced: 0,
      conflicts: 0,
      skipped: 0,
      recovered: 0
    }
  end

  # `at` is {actor, run, scope}: who writes, for which run, and the session
  # view of the run's domain that every node it writes to must be visible in.
  defp merge_group({actor, _run, _scope} = at, candidates, link_kind, titles, stats) do
    case link_kind do
      {:ok, link_kind} ->
        checks =
          Enum.group_by(
            candidates,
            &Ontology.check_kinds(link_kind, &1.subject_kind, &1.object_kind)
          )

        {valid, rejected} = Map.pop(checks, :ok, [])

        stats =
          Enum.reduce(rejected, stats, fn {{:error, violation}, members}, stats ->
            skip(actor, members, kind_skip_note(violation), stats)
          end)

        merge_valid(at, valid, link_kind, titles, stats)

      {:error, note} ->
        skip(actor, candidates, note, stats)
    end
  end

  defp kind_skip_note({:kinds_outside_link, key, :to, nil, _allowed}),
    do: "#{key} links to a node, and the candidate names no object_kind"

  defp kind_skip_note({:kinds_outside_link, key, side, kind, _allowed}),
    do: "#{key} does not run #{side} #{kind}"

  defp merge_valid(_at, [], _link_kind, _titles, stats), do: stats

  defp merge_valid({actor, _run, _scope} = at, candidates, link_kind, titles, stats) do
    first = earliest(candidates)

    with {:ok, subject} <- node(at, first.subject_kind, first.subject) do
      {classes, unplaced} = classes(link_kind, candidates, titles)

      stats =
        Enum.reduce(unplaced, stats, fn {members, note}, stats ->
          skip(actor, members, note, stats)
        end)

      stats =
        classes
        |> Enum.sort_by(&{sort_time(&1.valid_from), &1.key})
        |> place_all(at, link_kind, subject, stats)
        |> restrand(at, link_kind, subject, titles, 3)

      order(actor, subject, link_kind)
      stats
    else
      {:error, note} -> skip(actor, candidates, note, stats)
    end
  end

  # A value that lands inside another value's episode splits it: the
  # candidates an earlier pass folded into that fact from after the new
  # value's start belong to an episode of their own, as one pass over every
  # candidate would have placed them. They are placed again, so Sam, Ana,
  # Sam ends the same whatever order the three arrived in. The first fact
  # keeps citing their sources: a citation is never deleted.
  defp restrand(stats, _at, _link_kind, _subject, _titles, 0), do: stats

  defp restrand(stats, at, %LinkKind{cardinality: :one} = link_kind, subject, titles, tries) do
    case stranded(subject.id, link_kind.key) do
      [] ->
        stats

      candidates ->
        {classes, _unplaced} = classes(link_kind, candidates, titles)

        classes
        |> Enum.sort_by(&{sort_time(&1.valid_from), &1.key})
        |> place_all(at, link_kind, subject, stats)
        |> restrand(at, link_kind, subject, titles, tries - 1)
    end
  end

  defp restrand(stats, _at, _link_kind, _subject, _titles, _tries), do: stats

  # Merged candidates of the slot's dated facts whose world time sits past
  # another value's start, on the far side of it from their fact's start.
  defp stranded(subject_id, predicate) do
    facts =
      subject_id
      |> slot(predicate)
      |> Enum.filter(&(&1.valid_from != nil and Fact.on_timeline?(&1)))

    by_id = Map.new(facts, &{&1.id, &1})
    ids = Map.keys(by_id)

    from(c in Candidate, where: c.fact_id in ^ids and c.status == :merged)
    |> Repo.all()
    |> Enum.filter(fn c ->
      fact = by_id[c.fact_id]
      at = Candidate.world_time(c)
      starts = for f <- facts, f.object_key != fact.object_key, do: f.valid_from
      at != nil and not same_episode?(fact.valid_from, at, starts)
    end)
  end

  defp skip(actor, candidates, note, stats) do
    skip!(actor, candidates, note)
    %{stats | skipped: stats.skipped + length(candidates)}
  end

  # The link kinds the pending candidates name, by key, in one query.
  defp link_kinds(candidates) do
    keys = candidates |> Enum.map(& &1.predicate) |> Enum.uniq()
    Map.new(Repo.all(from k in LinkKind, where: k.key in ^keys), &{&1.key, &1})
  end

  defp link_kind(link_kinds, predicate) do
    case link_kinds[predicate] do
      %LinkKind{status: :approved} = link_kind -> {:ok, link_kind}
      _ -> {:error, "#{predicate} is no approved link kind"}
    end
  end

  defp node(_at, nil, _name), do: {:error, "the candidate names no kind"}

  defp node({actor, run, scope}, kind, name) do
    case known(run, scope, kind, name) ||
           Ontology.create_node(actor, %{kind: kind, name: name, project_id: run.project_id}) do
      %Node{} = node ->
        in_domain(node, scope)

      {:ok, node} ->
        in_domain(node, scope)

      {:error, {:unknown_kind, kind}} ->
        {:error, "#{kind} is no approved kind"}

      {:error, {:proposed_kind, kind}} ->
        {:error, "#{kind} is no approved kind"}

      {:error, {:screen_unfinished, _, _} = reason} ->
        stop_pass!(reason)

      {:error, reason} ->
        {:error,
         "the node could not be found or made. " <>
           Ontic.Reason.words(reason, "A node of the import")}
    end
  end

  # The standing node of that name in either domain, so a name only the other
  # domain knows is held back and gets no entry of its own here.
  defp known(run, {:agent, domain}, kind, name) do
    Ontology.node_named(kind, Numbered.name(kind, name, run.project_id),
      domain: domain,
      domain_only: kind == "artifact"
    )
  end

  # A scan cut short says nothing about the candidates, so none is skipped
  # for it: the pass stops with them still pending, and Oban runs the merge
  # again.
  defp stop_pass!({:screen_unfinished, fields, why}) do
    raise "secret-scan did not finish on #{Enum.join(fields, ", ")} (#{why}); " <>
            "the merge stops and runs again"
  end

  # A node a session of the run's domain can read, or a note. A work run
  # meets a personal node when that alone holds the name (`known/4`); which domain a shared person
  # belongs to is the owner's call, so the merge writes nothing on it.
  defp in_domain(node, {:agent, domain} = scope) do
    case Ontology.get(node.id, as: scope) do
      {:ok, %Node{}} ->
        {:ok, node}

      _hidden ->
        {:error, outside("#{node.kind_key} #{node.name}", domain)}
    end
  end

  defp outside(what, domain),
    do: "#{what} is in the personal domain, which #{domain} sessions cannot read"

  # Folded values: `{classes, unplaced}`. Each class: %{key, keys, object,
  # valid_from, sources, candidates}. Keys are normalized values, with the
  # object kind in front for a link to a node; declared equivalences join
  # classes through a union over keys. A class that cannot be placed comes
  # back in `unplaced` as {members, note}, and the others go on.
  defp classes(link_kind, candidates, titles) do
    parents =
      Enum.reduce(candidates, %{}, fn c, parents ->
        key = key(link_kind, c, c.value)
        parents = Map.put_new(parents, key, key)

        Enum.reduce(c.equivalents || [], parents, fn other, parents ->
          other = key(link_kind, c, other)
          parents |> Map.put_new(other, other) |> union(key, other)
        end)
      end)

    groups = Enum.group_by(candidates, &root(parents, key(link_kind, &1, &1.value)))

    groups
    |> Enum.flat_map(fn {root, members} -> episodes(link_kind, root, members, groups) end)
    |> Enum.reduce({[], []}, fn {root, members, others}, {classes, unplaced} ->
      keys = for {key, _} <- parents, root(parents, key) == root, do: key

      with {:ok, valid_from} <- world_time(members),
           {:ok, object} <- object(link_kind, members) do
        class = %{
          key: root,
          keys: keys,
          object: object,
          valid_from: valid_from,
          sources: Enum.map(members, &source(&1, titles)),
          candidates: members,
          qualifiers: qualifiers(members),
          other_starts: others
        }

        {[class | classes], unplaced}
      else
        {:error, note} -> {classes, [{members, note} | unplaced]}
      end
    end)
  end

  defp qualifiers(members) do
    if Enum.any?(members, & &1.sent_by_agent),
      do: %{"note" => "An agent sent a source message for a person"},
      else: %{}
  end

  # A single-valued slot's members of one value, split where another value
  # starts between two of them, so each run of the value is an episode of
  # its own; members with no world time join the first. Each episode
  # carries the other values' times. A many-valued slot keeps one class.
  defp episodes(%LinkKind{cardinality: :one}, root, members, groups) do
    others =
      for {other, rest} <- groups,
          other != root,
          c <- rest,
          at = Candidate.world_time(c),
          at != nil,
          do: at

    {dated, undated} = Enum.split_with(members, &Candidate.world_time/1)

    dated
    |> Enum.sort_by(&sort_time(Candidate.world_time(&1)))
    |> Enum.chunk_while(
      [],
      fn c, run ->
        case run do
          [] ->
            {:cont, [c]}

          [last | _] ->
            if same_episode?(Candidate.world_time(last), Candidate.world_time(c), others),
              do: {:cont, [c | run]},
              else: {:cont, Enum.reverse(run), [c]}
        end
      end,
      fn
        [] -> {:cont, []}
        run -> {:cont, Enum.reverse(run), []}
      end
    )
    |> case do
      [] -> [undated]
      [first | rest] -> [first ++ undated | rest]
    end
    |> Enum.map(&{root, &1, others})
  end

  defp episodes(_link_kind, root, members, _groups), do: [{root, members, []}]

  defp key(%LinkKind{object: :node}, candidate, value),
    do: norm(candidate.object_kind) <> "\n" <> norm(value)

  defp key(_link_kind, _candidate, value), do: norm(value)

  # A class's world time: the earliest of its members that have one.
  defp world_time(members) do
    case members |> Enum.map(&Candidate.world_time/1) |> Enum.reject(&is_nil/1) do
      [] -> {:error, "it has no world time: neither the text nor its source says when"}
      times -> {:ok, Enum.min(times, DateTime)}
    end
  end

  defp union(parents, a, b) do
    {ra, rb} = {root(parents, a), root(parents, b)}
    if ra == rb, do: parents, else: Map.put(parents, max(ra, rb), min(ra, rb))
  end

  defp root(parents, key) do
    case Map.fetch!(parents, key) do
      ^key -> key
      parent -> root(parents, parent)
    end
  end

  defp object(%LinkKind{object: :value}, members), do: {:ok, {:value, earliest(members).value}}

  # A link to a node names its node only when the class is placed
  # (`resolved/2`), so a name that folds into a fact makes no node.
  defp object(%LinkKind{object: :node, key: key}, members) do
    case earliest(members) do
      %Candidate{object_kind: nil} ->
        {:error, "#{key} links to a node, and the candidate names no object_kind"}

      first ->
        {:ok, {:name, first.object_kind, first.value}}
    end
  end

  # Many-valued: side by side. Single-valued: by world time, each value
  # placed against what stands when its turn comes, as `write/7` reads the
  # slot afresh. A value at the time of a standing one disagrees with it; a
  # value at a time nothing stands at lands in order, whatever was placed,
  # folded or skipped before it at that time.
  defp place_all(classes, at, link_kind, subject, stats) do
    mode = if link_kind.cardinality == :many, do: :side_by_side, else: :in_order
    Enum.reduce(classes, stats, &place(&1, at, link_kind, subject, mode, &2))
  end

  # A value a fact holds folds into it, when a session of the run's domain
  # can read that fact. Any other value names its node now, and then a value
  # at the time of a standing one disagrees with it and a value at another
  # time lands in order.
  defp place(class, {actor, run, scope} = at, link_kind, subject, mode, stats) do
    facts = slot(subject.id, link_kind.key)

    result =
      case holder(facts, class, mode) do
        %Fact{} = holder ->
          with :ok <- readable(holder, scope), do: fold(actor, holder, class)

        nil ->
          with {:ok, class} <- resolved(at, class),
               do: write(actor, run, link_kind, subject, class, mode, facts)
      end

    case result do
      {:ok, %{fact: fact, outcome: outcome}} ->
        mark!(actor, class.candidates, fact)
        count(stats, fact, outcome)

      {:skip, note} ->
        skip(actor, class.candidates, note, stats)

      {:error, {:screen_unfinished, _, _} = reason} ->
        stop_pass!(reason)

      {:error, :put_away} ->
        skip(actor, class.candidates, @put_away_note, stats)

      {:error, :retracted} ->
        skip(actor, class.candidates, retracted_note_text(), stats)

      {:error, reason} ->
        skip(actor, class.candidates, refusal_note(link_kind, reason), stats)
    end
  end

  # The ontology's link and value rules, as the skip note says them.
  defp refusal_note(link_kind, :cycle),
    do: "it would close a loop of #{link_kind.label} links, which #{link_kind.key} refuses"

  defp refusal_note(link_kind, :irreflexive),
    do: "it would link a node to itself, which #{link_kind.key} refuses"

  defp refusal_note(_link_kind, {:value_type, key, type, value}),
    do: "#{key} holds a #{type} value, and #{inspect(value)} is not one"

  defp refusal_note(_link_kind, {:value_not_allowed, key, value, allowed}),
    do: "#{key} takes one of #{Enum.join(allowed, ", ")}, and #{inspect(value)} is none of them"

  defp refusal_note(_link_kind, reason),
    do: "the merge could not write it. " <> Ontic.Reason.words(reason, "A fact of the import")

  defp resolved(at, %{object: {:name, kind, name}} = class) do
    case node(at, kind, name) do
      {:ok, node} -> {:ok, %{class | object: {:node, node}}}
      {:error, note} -> {:skip, note}
    end
  end

  defp resolved(_at, class), do: {:ok, class}

  # A fact a session of the run's domain cannot read takes nothing from the
  # run (ontic.backfill.merge_stays_in_domain): it links to a personal node,
  # or to one whose project moved to personal, so the value names a node
  # outside the run's domain and its candidates skip as that name would.
  defp readable(%Fact{} = fact, {:agent, domain} = scope) do
    case Ontology.get(fact.id, as: scope) do
      {:ok, %Fact{}} -> :ok
      _hidden -> {:skip, outside(hidden(fact), domain)}
    end
  end

  defp hidden(%Fact{object_node: %Node{} = node}), do: "#{node.kind_key} #{node.name}"
  defp hidden(%Fact{ref: ref}), do: ref

  defp write(actor, run, link_kind, subject, class, mode, facts) do
    standing = Enum.filter(facts, &Fact.standing?/1)

    if mode != :in_order or standing == [] or
         Enum.any?(standing, &same_time?(&1.valid_from, class.valid_from)),
       do: assert(actor, run, link_kind, subject, class),
       else: in_order(actor, run, standing, class)
  end

  defp assert(actor, run, link_kind, subject, class) do
    Ontology.assert(
      actor,
      Map.merge(object_attrs(class.object), %{
        subject_id: subject.id,
        predicate: link_kind.key,
        project_id: run.project_id,
        valid_from: class.valid_from,
        qualifiers: class.qualifiers,
        sources: class.sources
      })
    )
  end

  # A value later than every standing value replaces all of them in one
  # change, the values of a conflict included, so a write refused halfway
  # never leaves one of them standing against the new value. An older value
  # lands replaced by the earliest standing value after it.
  defp in_order(actor, run, standing, class) do
    case Enum.filter(standing, &later?(&1.valid_from, class.valid_from)) do
      [] -> replace(actor, run, standing, class)
      later -> replace(actor, run, [Enum.min_by(later, &sort_time(&1.valid_from))], class)
    end
  end

  defp replace(actor, run, current, class) do
    new =
      class.object
      |> object_attrs()
      |> Map.merge(%{
        valid_from: class.valid_from,
        qualifiers: class.qualifiers,
        project_id: run.project_id
      })

    case Ontology.replace(actor, Enum.map(current, & &1.id), new, class.sources) do
      {:ok, %{fact: fact, outcome: :landed_replaced}} ->
        {:ok, %{fact: fact, outcome: :replaced}}

      {:ok, %{fact: fact, outcome: :replaced}} ->
        {:ok, %{fact: fact, outcome: :replaced}}

      {:ok, %{fact: fact}} ->
        {:ok, %{fact: fact, outcome: :merged}}

      error ->
        error
    end
  end

  defp object_attrs({:value, value}), do: %{value: value}
  defp object_attrs({:node, node}), do: %{object_id: node.id}

  defp holds?(%Fact{object_node_id: nil, value_text: text}, %{keys: keys}),
    do: is_binary(text) and norm(text) in keys

  # A link holds a name when its node has the name's kind and name. A
  # retired node holds none: the name resolves to a node of its own.
  defp holds?(%Fact{object_node: %Node{retired_at: nil} = node}, %{keys: keys}),
    do: (norm(node.kind_key) <> "\n" <> node.name_key) in keys

  defp holds?(_fact, _class), do: false

  # The fact a class's value folds into. Side by side, the standing fact
  # that holds it: the merge never replaces a many-valued fact, so a
  # replaced one was ended by hand, and a value only it holds stands again
  # beside the rest. In order, the fact holding it whose episode the class
  # belongs to: no other value starts strictly between the class's time and
  # the fact's start. So a value that comes back after another (Sam, Ana,
  # Sam) opens an episode of its own instead of sliding the first one
  # forward or the last one back across the value between them, and a value
  # at another value's start joins its own episode, as one pass folds it.
  defp holder(facts, class, :side_by_side) do
    Enum.find(facts, &(is_nil(&1.retired_at) and holds?(&1, class) and Fact.standing?(&1)))
  end

  defp holder(facts, class, :in_order) do
    starts = other_starts(facts, class)

    facts
    |> Enum.filter(&(holds?(&1, class) and Fact.on_timeline?(&1) and &1.valid_from != nil))
    |> Enum.sort_by(&{not Fact.standing?(&1), sort_time(&1.valid_from)})
    |> Enum.find(&same_episode?(&1.valid_from, class.valid_from, starts))
  end

  # When the slot's other values start: its facts on the timeline that hold
  # another value, and the run's other classes for this slot.
  defp other_starts(facts, class) do
    from_facts =
      for f <- facts,
          f.valid_from != nil and Fact.on_timeline?(f) and not holds?(f, class),
          do: f.valid_from

    from_facts ++ Map.get(class, :other_starts, [])
  end

  defp same_episode?(start, at, starts) do
    {lo, hi} = if later?(start, at), do: {at, start}, else: {start, at}
    not Enum.any?(starts, &(later?(&1, lo) and later?(hi, &1)))
  end

  # Every fact of one subject and predicate that is not retired, oldest
  # recorded first, each with the node it links to.
  defp slot(subject_id, predicate) do
    Repo.all(
      from f in Fact,
        where: f.subject_id == ^subject_id and f.predicate == ^predicate and is_nil(f.retired_at),
        order_by: [asc: f.inserted_at],
        preload: [:object_node]
    )
  end

  # Folds a class into the fact that holds its value: the fact cites the
  # class's sources and, when the class is older, starts at its world time,
  # as one pass over all the candidates would have placed it. Only an
  # unreviewed fact no agent changed, outside an open conflict, moves: a
  # fact that replaced one the owner reviewed keeps its start, so it never
  # slides behind their value and leaves its Override with nothing to act on.
  defp fold(actor, fact, class) do
    start = if later?(fact.valid_from, class.valid_from) and movable?(fact), do: class.valid_from
    cite(actor, fact, class.sources, start)
  end

  defp movable?(%Fact{review: :unreviewed, agent_changed: false, status: status} = fact) do
    lost? = status == :replaced and not Fact.on_timeline?(fact)

    not lost? and
      not Repo.exists?(
        from c in Conflict,
          where: c.status == :open and (c.fact_a_id == ^fact.id or c.fact_b_id == ^fact.id)
      )
  end

  defp movable?(_fact), do: false

  # Cites `specs` on `fact` as `Ontic.Ontology.assert/3` cites them on an
  # equal standing fact: one sources row per kind and locator and one
  # fact_sources row per fact and source, under the ontology's lock on
  # (subject, predicate). It reaches the replaced facts assert/3 cannot, and
  # moves the fact's start back to `start` when one is given.
  defp cite(actor, %Fact{} = fact, specs, start \\ nil) do
    actor
    |> Ledger.transact(
      "Cited #{length(specs)} sources on #{fact.ref}",
      fn change ->
        Ontology.lock_fact_slot!(fact.subject_id, fact.predicate)

        fact =
          if start,
            do: fact |> Ecto.Changeset.change(valid_from: start) |> Repo.update!(),
            else: fact

        specs
        |> Enum.with_index()
        |> Enum.each(fn {spec, i} ->
          source =
            source!(
              %{spec | locator: change.texts[{:locator, i}], title: change.texts[{:title, i}]},
              fact.project_id
            )

          unless Repo.exists?(
                   from fs in FactSource,
                     where: fs.fact_id == ^fact.id and fs.source_id == ^source.id
                 ) do
            Repo.insert!(%FactSource{
              fact_id: fact.id,
              source_id: source.id,
              excerpt: FactSource.cap(change.texts[{:excerpt, i}]),
              project_id: fact.project_id
            })
          end
        end)

        {:ok, %{fact: fact, outcome: :merged}}
      end,
      texts: source_texts(specs)
    )
    |> case do
      {:ok, {_change, result}} -> {:ok, result}
      error -> error
    end
  end

  defp source_texts(specs) do
    specs
    |> Enum.with_index()
    |> Enum.reduce(%{}, fn {spec, i}, texts ->
      texts
      |> Map.put({:excerpt, i}, {FactSource, :excerpt, spec.excerpt})
      |> Map.put({:locator, i}, {Source, :locator, spec.locator})
      |> Map.put({:title, i}, {Source, :title, spec.title})
    end)
  end

  defp source!(spec, project_id) do
    locator_key = Source.locator_key(spec.locator)

    Source.insert_or_get!(%Source{
      kind: spec.kind,
      locator: spec.locator,
      locator_key: locator_key,
      author_account_id: spec.author_account_id,
      observed_at: spec.observed_at,
      title: spec.title,
      project_id: project_id
    })
  end

  # Orders a single-valued (subject, predicate) by world time, as one pass
  # over every candidate would (`Ontic.Ontology.order!/4`).
  # `Ontic.Ontology.replace/5` places a value against the one fact it is
  # given, and a fold can move a fact's start back, so after a later pass a
  # value can run past the next one, stay replaced with nothing after it,
  # or share the latest time with a value it never met. A change that turns
  # out to write nothing rolls back.
  #
  # The slot's candidates are merged by now, so no later pass orders it
  # again: nothing here may be refused. The reason holds Ontic's words, an
  # approved predicate and a name screened when its node was made, so it
  # skips the screen, and any outcome but these two raises.
  defp order(actor, subject, %LinkKind{cardinality: :one, key: predicate}) do
    if Ontology.ordered?(subject.id, predicate) do
      :ok
    else
      actor
      |> Ledger.transact(
        "Ordered #{subject.name} #{predicate} by world time",
        fn change ->
          Ontology.lock_fact_slot!(subject.id, predicate)

          if Ontology.order!(actor, change, subject.id, predicate) == 0,
            do: {:error, :in_order},
            else: {:ok, :ordered}
        end,
        screen_reason: false
      )
      |> case do
        {:ok, _ordered} -> :ok
        {:error, :in_order} -> :ok
      end
    end
  end

  defp order(_actor, _subject, _link_kind), do: :ok

  defp count(stats, fact, outcome) do
    stats = %{stats | fact_ids: MapSet.put(stats.fact_ids, fact.id)}

    case outcome do
      :created -> %{stats | created: stats.created + 1}
      :merged -> %{stats | merged: stats.merged + 1}
      :replaced -> %{stats | replaced: stats.replaced + 1}
      :conflict -> %{stats | conflicts: stats.conflicts + 1}
    end
  end

  defp mark!(actor, candidates, fact) do
    ids = Enum.map(candidates, & &1.id)

    {:ok, _} =
      Ledger.transact(actor, "Merged #{length(ids)} candidates into #{fact.ref}", fn _change ->
        {n, _} =
          Repo.update_all(from(c in Candidate, where: c.id in ^ids),
            set: [status: :merged, fact_id: fact.id, updated_at: DateTime.utc_now()]
          )

        {:ok, n}
      end)

    :ok
  end

  defp skip!(actor, candidates, note) do
    ids = Enum.map(candidates, & &1.id)

    # The reason names no node and quotes no candidate: a work session
    # reads it as this change's whole story (status.since), and the note
    # can name a personal node.
    {:ok, _} =
      Ledger.transact(actor, "Skipped #{length(ids)} candidates", fn _change ->
        {n, _} =
          Repo.update_all(from(c in Candidate, where: c.id in ^ids),
            set: [status: :skipped, note: note, updated_at: DateTime.utc_now()]
          )

        {:ok, n}
      end)

    :ok
  end

  defp source(%Candidate{} = c, titles) do
    %{
      kind: c.source_kind,
      locator: c.locator,
      observed_at: c.observed_at,
      author_account_id: c.author_account_id,
      excerpt: c.excerpt,
      title: title(c, titles)
    }
  end

  # A Slack candidate's locator names the channel its chunk read, the
  # approved list entry's id or name, so the entry's name travels with it
  # and becomes the source's title (ontic.backfill.slack_sources_titled).
  defp title(%Candidate{source_kind: kind, locator: %{"channel" => channel}}, titles)
       when kind in [:slack_message, :slack_thread],
       do: titles[channel]

  defp title(_candidate, _titles), do: nil

  # The titles of the run's approved Slack channels, by the channel their
  # chunks read (`Ontic.Sources.slack_titles/1`).
  defp titles(%Run{source_list_id: id}) when is_binary(id) do
    case Repo.get(Ontic.Sources.List, id) do
      %{sources: sources} -> Sources.slack_titles(sources)
      nil -> %{}
    end
  end

  defp titles(_run), do: %{}

  defp earliest(candidates),
    do:
      Enum.min_by(
        candidates,
        &{sort_time(Candidate.world_time(&1)), DateTime.to_unix(&1.inserted_at, :microsecond)}
      )

  @doc "A value as the merge compares it: trimmed, lower case, runs of whitespace as one space."
  @spec norm(String.t() | nil) :: String.t()
  def norm(nil), do: ""
  def norm(value), do: Node.normalize(value)

  # nil sorts last, so a member with no world time never gives a class its
  # wording; a class with no world time at all is never placed.
  defp sort_time(%DateTime{} = at), do: {0, DateTime.to_unix(at, :microsecond)}
  defp sort_time(nil), do: {1, 0}

  defp later?(%DateTime{} = a, %DateTime{} = b), do: DateTime.compare(a, b) == :gt
  defp later?(_a, _b), do: false

  defp same_time?(nil, nil), do: true
  defp same_time?(%DateTime{} = a, %DateTime{} = b), do: DateTime.compare(a, b) == :eq
  defp same_time?(_a, _b), do: false
end
