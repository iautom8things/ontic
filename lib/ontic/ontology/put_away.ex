defmodule Ontic.Ontology.PutAway do
  @moduledoc """
  Puts many facts away at once (ontic.ontology.req.put_away): the ones that
  Ontic collected by itself and no session ever looked up. Put away is not
  taken back. The value may be true, so an agent never hears that it was
  withdrawn. It only leaves what agents read, and Undo brings all of it back.

  `Ontic.Ontology.put_away/3` is the owner's way in. The caller names the
  kinds of subject. A standing fact of the project about one of them goes when
  all of this holds:

    * a background reader or Ontic itself wrote it, and no person or agent
      wrote it or added a source to it;
    * no tool gave it to a session, a background reader's sessions aside;
    * the owner never reviewed it, and it waits for no answer: it is in no
      conflict and replaced nothing they confirmed;
    * no confirmed fact was derived from it, directly or through others.

  Every row is changed by one statement for each portion, all in one
  transaction. A row costs its history entry and little else, so SQLite's one
  writer is free again after a moment, and a crash leaves all or nothing.
  """
  import Ecto.Query

  alias Ontic.{Ledger, Repo}
  alias Ontic.Ledger.Change
  alias Ontic.Ontology.{Derivation, Fact, FactSource, Kind, LinkKind}
  alias Ontic.Projects.Project
  alias Ontic.Sessions.Session
  alias Ontic.Tools.ServedRef

  @stay ~w(decision person project repo note domain)
  @reason "Put away "
  @examples 20
  # SQLite takes 32,766 bind parameters a statement.
  @portion 5_000

  @type survey :: %{
          project: String.t(),
          total: non_neg_integer(),
          by_kind: %{String.t() => pos_integer()},
          stays: %{atom() => pos_integer()},
          examples: [String.t()],
          change_id: String.t() | nil
        }

  @doc """
  Counts what would go, by kind, with examples, and what stays of the same
  kinds and why. Writes only with `apply: true`.
  """
  @spec run(Ledger.actor(), Project.t(), keyword()) :: {:ok, survey()} | {:error, term()}
  def run(actor, %Project{} = project, opts) do
    with {:ok, kinds} <- kinds(opts[:subjects]) do
      {going, staying} = project |> standing(kinds) |> split()

      survey = %{
        project: project.slug,
        total: length(going),
        by_kind: Enum.frequencies_by(going, & &1.kind),
        stays: Enum.frequencies_by(staying, &elem(&1, 0)),
        examples: going |> Enum.take_random(@examples) |> Enum.map(&line/1),
        change_id: nil
      }

      if opts[:apply] == true and going != [],
        do: apply!(actor, project, going, survey),
        else: {:ok, survey}
    end
  end

  @doc "Whether `change` is one that put facts away."
  @spec change?(Change.t()) :: boolean()
  def change?(%Change{actor_kind: :owner, reason: reason}),
    do: is_binary(reason) and String.starts_with?(reason, @reason)

  def change?(%Change{}), do: false

  @doc """
  Brings back every fact `change` put away, in one change that names it. One
  whose statement was written again since, or whose single value was, stays
  away, since the newer fact stands in its place.
  """
  @spec undo(Ledger.actor(), Change.t()) :: {:ok, Change.t()} | {:error, term()}
  def undo(actor, %Change{} = change) do
    actor
    |> Ledger.transact(
      "Undid: #{change.reason}",
      fn undo ->
        if Repo.exists?(
             from c in Change, where: c.undoes_change_id == ^change.id and c.id != ^undo.id
           ) do
          {:error, :changed_since}
        else
          for ids <- change.id |> returning() |> Enum.chunk_every(@portion),
              do: update!(ids, nil, nil)

          {:ok, change}
        end
      end,
      undoes_change_id: change.id
    )
    |> case do
      {:ok, {_undo, change}} -> {:ok, change}
      error -> error
    end
  end

  @doc """
  Whether a write that nobody asked for would bring back what was put away: a
  fact of this subject and predicate was.
  """
  @spec bars?(Ledger.actor(), keyword(), String.t(), String.t()) :: boolean()
  def bars?(actor, opts, subject_id, predicate) do
    (collector?(actor) or opts[:by_itself] == true) and
      Repo.exists?(
        from f in Fact,
          where:
            f.subject_id == ^subject_id and f.predicate == ^predicate and
              f.end_reason == :put_away
      )
  end

  defp collector?({:backfill, _run}), do: true
  defp collector?({:system, _name}), do: true
  defp collector?(_actor), do: false

  defp kinds(subjects) do
    asked = subjects |> List.wrap() |> Enum.map(&to_string/1) |> Enum.uniq()
    known = Repo.all(from k in Kind, where: k.key in ^asked, select: k.key)

    cond do
      asked == [] -> {:error, :no_subjects}
      asked -- known != [] -> {:error, {:unknown_kinds, asked -- known}}
      asked -- @stay != asked -> {:error, {:kinds_stay, asked -- (asked -- @stay)}}
      true -> {:ok, asked}
    end
  end

  ## What goes

  defp standing(%Project{id: id}, kinds) do
    from f in Fact,
      as: :fact,
      join: s in assoc(f, :subject),
      as: :subject,
      left_join: o in assoc(f, :object_node),
      as: :object,
      where: f.project_id == ^id and is_nil(f.retired_at) and f.status != :replaced,
      where: s.kind_key in ^kinds
  end

  # Each standing fact with the first reason it stays, or alone when it goes.
  defp split(standing) do
    rows =
      Repo.all(
        from [fact: f, subject: s, object: o] in standing,
          select: %{
            id: f.id,
            ref: f.ref,
            kind: s.kind_key,
            name: s.name,
            predicate: f.predicate,
            value: coalesce(f.value_text, o.name),
            review: f.review,
            waits?: f.status == :conflict or f.agent_changed
          }
      )

    ids = Enum.map(rows, & &1.id)
    collected = collected(ids)
    cited = cited_on_purpose(ids)
    looked_up = rows |> Enum.map(& &1.ref) |> looked_up()
    premises = premises_of_confirmed()

    {staying, going} =
      rows
      |> Enum.map(fn row ->
        why =
          cond do
            row.review != :unreviewed -> :reviewed
            row.waits? -> :waits_for_an_answer
            row.id not in collected or row.id in cited -> :written_on_purpose
            row.ref in looked_up -> :looked_up
            row.id in premises -> :a_confirmed_fact_rests_on_it
            true -> nil
          end

        {why, row}
      end)
      |> Enum.split_with(&elem(&1, 0))

    {Enum.map(going, &elem(&1, 1)), staying}
  end

  # The reads below name the rows they want. Joined to the facts, the ledger was
  # at times read whole for every one of them: after many writes Postgres knows
  # the new size of some tables before that of others, and then plans badly.

  # A fact whose first write the ledger does not know counts as written on
  # purpose.
  defp collected(ids) do
    set(ids, fn part ->
      from r in written("facts", part), where: r.op == "INSERT", where: ^by_itself()
    end)
  end

  defp cited_on_purpose(ids) do
    facts =
      for part <- Enum.chunk_every(ids, @portion),
          source <-
            Repo.all(
              from fs in FactSource, where: fs.fact_id in ^part, select: {fs.id, fs.fact_id}
            ),
          into: %{},
          do: source

    facts
    |> Map.keys()
    |> set(&from(written("fact_sources", &1), where: ^dynamic(not (^by_itself()))))
    |> MapSet.new(&Map.fetch!(facts, &1))
  end

  # The ids of these rows, once for each change that wrote one.
  defp written(table, ids) do
    from r in "change_rows",
      join: c in Change,
      as: :change,
      on: c.id == type(r.change_id, Ecto.UUID),
      where: r.table_name == ^table and r.row_id in ^ids,
      select: r.row_id
  end

  # `collector?/1` over the ledger's rows.
  defp by_itself do
    dynamic(
      [change: c],
      c.actor_kind in [:backfill, :system]
    )
  end

  # A session this machine has no row for is another machine's, so it counts.
  defp looked_up(refs) do
    set(refs, fn part ->
      from r in ServedRef,
        left_join: s in Session,
        on: s.id == r.session_id,
        where: r.ref in ^part and (is_nil(s.id) or s.kind != :extractor),
        select: r.ref
    end)
  end

  defp premises_of_confirmed do
    from(d in Derivation.active(),
      join: f in Fact,
      on: f.id == d.derived_fact_id,
      where: f.review == :confirmed and is_nil(f.retired_at) and f.status != :replaced,
      select: d.premise_fact_id
    )
    |> set()
    |> with_their_premises()
  end

  defp with_their_premises(ids) do
    further =
      for part <- Enum.chunk_every(ids, @portion),
          id <-
            Repo.all(
              from d in Derivation.active(),
                where: d.derived_fact_id in ^part,
                select: d.premise_fact_id
            ),
          id not in ids,
          into: MapSet.new(),
          do: id

    if MapSet.size(further) == 0,
      do: ids,
      else: ids |> MapSet.union(further) |> with_their_premises()
  end

  defp set(query), do: query |> Repo.all() |> MapSet.new()

  # What `query` finds of `keys`, a portion at a time.
  defp set(keys, query) do
    for part <- Enum.chunk_every(keys, @portion),
        found <- part |> query.() |> Repo.all(),
        into: MapSet.new(),
        do: found
  end

  defp line(row), do: "#{row.ref} #{row.kind} #{row.name}: #{row.predicate} #{row.value}"

  ## Writing

  defp apply!(actor, project, going, survey) do
    actor
    |> Ledger.transact("#{@reason}#{length(going)} facts of #{project.name}", fn _change ->
      at = DateTime.utc_now()

      # One reviewed, replaced or put away since the count stays as it is.
      count =
        for ids <- going |> Enum.map(& &1.id) |> Enum.chunk_every(@portion),
            reduce: 0,
            do: (count -> count + update!(ids, at, :put_away))

      {:ok, count}
    end)
    |> case do
      {:ok, {change, count}} -> {:ok, %{survey | total: count, change_id: change.id}}
      error -> error
    end
  end

  # updated_at keeps saying when the fact itself last changed.
  defp update!(ids, at, :put_away) do
    {count, _} =
      Repo.update_all(
        from(f in Fact,
          where: f.id in ^ids and is_nil(f.retired_at) and f.status == :current,
          where: f.review == :unreviewed and not f.agent_changed
        ),
        set: [retired_at: at, end_reason: :put_away]
      )

    count
  end

  defp update!(ids, nil, nil) do
    {count, _} =
      Repo.update_all(from(f in Fact, where: f.id in ^ids and f.end_reason == :put_away),
        set: [retired_at: nil, end_reason: nil]
      )

    count
  end

  defp returning(change_id) do
    written =
      Repo.all(
        from r in "change_rows",
          where: r.change_id == type(^change_id, Ecto.UUID) and r.table_name == "facts",
          select: r.row_id
      )

    # All are read before one is written, so none meets another that is back.
    away =
      for ids <- Enum.chunk_every(written, @portion),
          fact <-
            Repo.all(
              from f in Fact,
                where: f.id in ^ids and f.end_reason == :put_away,
                select: {f.id, {f.subject_id, f.predicate}, f.object_key}
            ),
          do: fact

    cardinality = Map.new(Repo.all(from k in LinkKind, select: {k.key, k.cardinality}))
    standing = away |> Enum.map(fn {_id, {subject, _}, _key} -> subject end) |> standing_about()

    for {id, {_subject, predicate} = about, key} <- away,
        newer = Map.get(standing, about, MapSet.new()),
        not newer?(cardinality[predicate], newer, key),
        do: id
  end

  # Whether a fact that stands now took the place of one with this value.
  defp newer?(nil, _newer, _key), do: false
  defp newer?(:one, newer, _key), do: MapSet.size(newer) > 0
  defp newer?(_many, newer, key), do: key in newer

  # The values that stand now, by subject and predicate.
  defp standing_about(subjects) do
    for part <- subjects |> Enum.uniq() |> Enum.chunk_every(@portion),
        {about, key} <-
          Repo.all(
            from g in Fact,
              where: g.subject_id in ^part and is_nil(g.retired_at) and g.status != :replaced,
              select: {{g.subject_id, g.predicate}, g.object_key}
          ),
        reduce: %{},
        do: (all -> Map.update(all, about, MapSet.new([key]), &MapSet.put(&1, key)))
  end
end
