defmodule Ontic.Turns.Evidence do
  @moduledoc """
  One row per claim version and delivery channel. Only a marker with a
  matching visible delivery earns credit, including on eval turns.
  """
  use Ontic, :schema
  import Ecto.Query
  alias Ontic.Context.TruthSet
  alias Ontic.Domains.ProfileDomain
  alias Ontic.Tools.Visible
  alias Ontic.Repo
  alias Ontic.Sessions.{Session, Turn}

  schema "turn_truth_refs" do
    field :session_id, Ecto.UUID
    field :turn_seq, :integer
    field :channel, Ecto.Enum, values: [:brief, :tool]
    field :retained, :boolean, default: false
    field :ref, :string
    field :digest, :string
    field :decision, :boolean
  end

  # Eight bind parameters a row. SQLite takes 32,766 a statement.
  @chunk 4_000

  @uncited_days 14

  def record(session_id, seq, channel, pins) do
    pins
    |> Enum.map(
      &Map.merge(&1, %{
        id: Ecto.UUID.generate(version: 7),
        session_id: session_id,
        turn_seq: seq,
        channel: if(channel == :retained, do: :brief, else: channel),
        retained: channel == :retained
      })
    )
    |> Enum.chunk_every(@chunk)
    |> Enum.each(&Repo.insert_all(__MODULE__, &1, on_conflict: :nothing))
  end

  def credited(_, _, []), do: []

  def credited(session_id, seq, markers) do
    delivered =
      Repo.all(
        from e in __MODULE__,
          where: e.session_id == ^session_id and e.turn_seq == ^seq,
          select: e.ref
      )
      |> MapSet.new()

    Enum.filter(markers, &MapSet.member?(delivered, &1))
  end

  @doc "For how many days a turn keeps the facts that it was given and did not cite."
  @spec uncited_days() :: pos_integer()
  def uncited_days, do: @uncited_days

  @doc """
  The rows from before `before` whose fact their turn did not cite. What a turn cited stays, so
  its receipt keeps it.
  """
  @spec uncited_before(DateTime.t()) :: Ecto.Query.t()
  def uncited_before(before) do
    from e in __MODULE__,
      left_join: t in Turn,
      on: t.session_id == e.session_id and t.seq == e.turn_seq,
      where: e.id < ^Ontic.UUID.floor(before),
      where: is_nil(t.id) or is_nil(t.cited_refs) or e.ref not in t.cited_refs
  end

  # Corrections still count as changes to the original claim. Other retired
  # claims stay in the receipt's watch list so Undo can restore their counts.
  defmacrop visible_claim(fact) do
    quote do
      is_nil(unquote(fact).retired_at) or
        (unquote(fact).review == :corrected and is_nil(unquote(fact).end_reason))
    end
  end

  @doc """
  Count distinct refs per turn, comparing the pinned versions with today's facts. An older turn
  than `uncited_days/0` has `cited_only`: its other facts are gone or go tonight, so none is
  listed and its counts of what it was given say nothing.
  """
  def receipts(keys, focus \\ :all, scope \\ :all)
  def receipts([], _focus, _), do: %{}

  def receipts(keys, focus, scope) do
    young = DateTime.add(DateTime.utc_now(), -@uncited_days, :day)

    filter =
      keys
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(fn {id, seqs} ->
        dynamic([delivery: e], e.session_id == ^id and e.turn_seq in ^seqs)
      end)
      |> any_of()

    from([fact: f] in Visible.facts_query(),
      join: e in __MODULE__,
      as: :delivery,
      on: e.ref == f.ref,
      join: s in Session,
      as: :author,
      on: s.id == e.session_id,
      join: t in Turn,
      on: t.session_id == e.session_id and t.seq == e.turn_seq,
      where: ^filter,
      where: t.inserted_at >= ^young or e.ref in t.cited_refs,
      select: %{
        e: e,
        cited: t.cited_refs,
        cited_only: t.inserted_at < ^young,
        fact: f,
        visible: visible_claim(f)
      }
    )
    |> scoped_facts(focus)
    |> authorized(scope)
    |> Repo.all()
    |> with_needs_review()
    |> Enum.group_by(fn {{e, _, _, _}, _} -> {e.session_id, e.turn_seq} end)
    |> Map.new(fn {key, [{_, cited_only} | _] = rows} ->
      pins = for {pin, _} <- rows, do: pin
      {key, pins |> summary(scope) |> Map.put(:cited_only, cited_only)}
    end)
  end

  # Many turns carry the same facts, so each fact is looked up once.
  defp with_needs_review(rows) do
    facts =
      rows
      |> Enum.uniq_by(& &1.fact.id)
      |> Enum.map(& &1.fact)
      |> Ontic.Ontology.attach_needs_review()
      |> Map.new(&{&1.id, &1})

    for row <- rows,
        do: {{row.e, row.cited, facts[row.fact.id], row.visible}, row.cited_only}
  end

  # A leading `false` would make SQLite read the whole table instead of an index.
  defp any_of(conditions), do: Enum.reduce(conditions, &dynamic(^&2 or ^&1))

  @doc "Visible write and premise keys for each originating session, by fact ref or ID."
  def visible_writes(writes, focus, scope \\ :all)
  def visible_writes([], _focus, _), do: MapSet.new()

  def visible_writes(writes, focus, scope) do
    pairs =
      writes
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(fn {id, refs} ->
        ids = for ref <- refs, {:ok, uuid} <- [Ontic.UUID.cast_text(ref)], do: uuid
        dynamic([fact: f, author: s], s.id == ^id and (f.ref in ^refs or f.id in ^ids))
      end)
      |> any_of()

    from([fact: f] in Visible.facts_query(),
      join: s in Session,
      as: :author,
      on: ^pairs,
      where: visible_claim(f),
      select: {s.id, f.ref, f.id}
    )
    |> scoped_facts(focus)
    |> authorized(scope)
    |> Repo.all()
    |> Enum.flat_map(fn {session, ref, id} -> [{session, ref}, {session, id}] end)
    |> MapSet.new()
    |> MapSet.intersection(MapSet.new(writes))
  end

  defp authorized(query, :all), do: query
  defp authorized(query, :none), do: where(query, false)

  defp authorized(query, scope) do
    ids = from [fact: f] in scope, select: f.id
    from [fact: f] in query, where: f.id in subquery(ids)
  end

  # The same author rule applies to personal sources without a fact marker.
  def personal_session?(nil), do: false
  def personal_session?(id), do: MapSet.member?(personal_sessions([id]), id)

  def personal_sessions([]), do: MapSet.new()

  def personal_sessions(ids) do
    from(s in Session,
      join: d in ProfileDomain,
      on: d.harness == s.harness and d.profile == s.profile,
      where: s.id in ^ids and s.domain == :personal and d.domain == :personal,
      select: s.id
    )
    |> Repo.all()
    |> MapSet.new()
  end

  defp scoped_facts(query, focus) do
    work = Visible.work_fact()

    from([fact: f, subject: subject, object: object, author: s] in query,
      where: is_nil(subject.retired_at) and is_nil(object.retired_at),
      left_join: d in ProfileDomain,
      as: :profile,
      on: d.harness == s.harness and d.profile == s.profile,
      where:
        ^dynamic(
          [author: s, profile: d],
          ^work or (s.domain == :personal and d.domain == :personal)
        ),
      where: ^focused(focus)
    )
  end

  @doc "The fact query for a thread's cached citation labels and links."
  def focused_facts({:opened, _domain} = reach),
    do: Ontic.Ontology.of_domain(Visible.facts_query(), reach)

  def focused_facts(focus), do: where(Visible.facts_query(), ^focused(focus))

  defp focused(:all), do: dynamic(true)
  defp focused(:work), do: Visible.work_fact()
  defp focused(:personal), do: dynamic(not (^Visible.work_fact()))

  defp focused({:space, slug}) do
    case Ontic.Spaces.by_slug(slug) do
      nil ->
        dynamic(false)

      space ->
        dynamic(
          [_, _, _, p, sp, op],
          ^focused(space.domain) and
            (is_nil(p.id) or p.space_id == ^space.id) and
            (is_nil(sp.id) or sp.space_id == ^space.id) and
            (is_nil(op.id) or op.space_id == ^space.id)
        )
    end
  end

  defp summary(pins, scope) do
    rows = for {e, cited, fact, true} <- pins, do: {e, cited, fact}

    refs = fn pred ->
      for {e, _, _} = row <- rows, pred.(row), uniq: true, do: e.ref
    end

    decisions = MapSet.new(refs.(fn {e, _, _} -> e.decision end))
    changed = MapSet.new(refs.(fn {e, _, f} -> TruthSet.digest(f) != e.digest end))
    cited = refs.(fn {e, cited, _} -> e.ref in cited end)
    context = refs.(fn {e, cited, _} -> e.ref not in cited end)
    order = fn ref -> {ref not in changed, ref not in decisions, ref} end

    cited = Enum.sort_by(cited, order)
    context = Enum.sort_by(context, order)

    summary = %{
      watch_refs: for({e, _, _, _} <- pins, uniq: true, do: e.ref),
      retained: length(refs.(fn {e, _, _} -> e.retained end)),
      brief: length(refs.(fn {e, _, _} -> e.channel == :brief and not e.retained end)),
      read: length(refs.(fn {e, _, _} -> e.channel == :tool end)),
      cited: length(cited),
      decisions: Enum.count(cited, &(&1 in decisions)),
      changed: MapSet.size(changed),
      cited_refs: cited,
      context_refs: context,
      changed_cited_refs: Enum.filter(cited, &(&1 in changed)),
      changed_context_refs: Enum.filter(context, &(&1 in changed))
    }

    if scope == :all do
      summary
    else
      ids = for {_, _, fact, _} <- pins, uniq: true, do: fact.id
      Map.put(summary, :watch_ids, ids)
    end
  end
end
