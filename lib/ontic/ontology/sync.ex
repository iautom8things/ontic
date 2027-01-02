defmodule Ontic.Ontology.Sync do
  @moduledoc """
  Keeps the facts of a project the same on all linked machines. This module holds
  what one machine does by itself: it says which facts it has, hands them out and
  takes them in. Matching projects, the link and the times are the caller's.

  Two machines compare in three steps, and one round makes them equal:

    1. `digests/2` on both sides, each with the name of the other. Only the buckets that
       differ go on.
    2. `ids/3` for those buckets on both sides. An id whose mark is missing here or
       different is fetched: `export/2` there, `import/3` here.
    3. `ids/3` here once more. An id whose mark is still missing there or different
       is pushed: `export/2` here, `import/3` there.

  A mark covers all that travels and can change: both counters, the life of the
  fact, its review, its sources, its derivations and whether the link to the fact it was
  corrected from is missing. It names nothing that differs
  between machines, so two machines that hold the same show the same mark, and two
  that changed one fact once each show different ones.

  A fact carries two counters. `life_rev` goes up when it ends or stands again,
  `review_rev` when its review changes. The higher one wins, each for itself.
  `Ontic.Ontology.Sync.Merge` has the whole rule.

  A fact stays home when its subject or object belongs to another domain than the
  project, or when the secret scan stops it. `digests/2` and `ids/3` leave out what
  is known to stay home, and `export/2` counts it.

  A fact that this machine refuses is remembered for a day, or until it changes. So
  long `digests/2` and `ids/3` show the machine it came from its own mark, and neither
  side sends the fact again. After that it is tried once more.

  While the owner has "Linked facts count as confirmed" off, what they confirmed on a linked
  machine waits for their review here, and so does the end of a fact that they confirmed here
  (`Ontic.Ontology.Sync.Said`). The mark still covers what the other machine said, so the two
  agree and nothing is sent twice.

  A fact brings the approved kinds and link kinds it needs
  (`Ontic.Ontology.Sync.Vocabulary`).

  A session's turn, an archive and an upload can only be opened where they lie, so such
  a source names its machine. When a machine gets a new name, its own sources get new
  keys: its facts travel once more, and the others then hold each such source under both
  names.
  """

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.{Repo, Secrets}
  alias Ontic.Ontology.Fact
  alias Ontic.Ontology.Sync.{Digests, Held, Intake, Merge, Rows, Said}
  alias Ontic.Projects.Project

  # One scan reads this many facts, and names those it stops by where it found something.
  @scan 100
  # No secret pattern runs across this line.
  @between "\n<>\n"

  @typedoc "0 to 255: the last byte of the fact's id, which is random in a UUIDv7."
  @type bucket :: 0..255

  @typedoc "16 hex characters over the state of one fact."
  @type mark :: String.t()

  @typedoc "One fact as a plain JSON map with string keys."
  @type row :: %{String.t() => term()}

  @typedoc "`domain`, `secret` or `unscreened` (the scan did not finish, so the next run tries again)."
  @type held :: %{String.t() => pos_integer()}

  @typedoc """
  `new` and `changed` were written, `same` was not. `refused` counts by reason:
  `invalid`, `domain`, `unknown_kind`, `elsewhere` (the fact or its statement stands here
  in another project, which is not touched) or `failed` (the database refused it).
  """
  @type outcome :: %{
          new: non_neg_integer(),
          changed: non_neg_integer(),
          same: non_neg_integer(),
          refused: %{String.t() => pos_integer()}
        }

  @doc """
  One digest for each bucket of `project` that holds a fact. Empty buckets are left
  out. Kept in memory until a fact of the project changes, so asking again costs
  almost nothing. `machine` is the linked machine that is compared with, by the name
  that `import/3` gets.
  """
  @spec digests(Project.t(), String.t() | nil) :: %{bucket() => String.t()}
  def digests(%Project{} = project, machine \\ nil), do: Digests.get(project, machine).digests

  @doc "The mark of each fact in `buckets`, by the fact's id. `machine` is as in `digests/2`."
  @spec ids(Project.t(), [bucket()], String.t() | nil) :: %{String.t() => mark()}
  def ids(%Project{} = project, buckets, machine \\ nil) when is_list(buckets) do
    marks = Digests.get(project, machine).marks

    for {_bucket, bucket} <- Map.take(marks, buckets),
        found <- Digests.split(bucket),
        into: %{},
        do: found
  end

  @doc """
  The facts with these ids, ready to be sent as JSON, and how many stay home and
  why. An id that is not a fact of `project` is left out without a word. The secret
  scan runs here, with no transaction open. A fact it stops is remembered with its
  mark and not scanned again before it changes.
  """
  @spec export(Project.t(), [String.t()]) :: %{rows: [row()], held: held()}
  def export(%Project{} = project, ids) when is_list(ids) do
    ids = for id <- ids, {:ok, id} <- [Ontic.UUID.cast_text(id)], uniq: true, do: id
    {rows, away} = Rows.outgoing(project, ids)
    marked = for {row, state} <- rows, do: {row, Merge.mark(state)}

    held =
      Map.new(
        Repo.all(from h in Held.known(), where: h.fact_id in ^ids, select: {h.fact_id, h.mark})
      )

    {before, marked} = Enum.split_with(marked, fn {row, mark} -> held[row["id"]] == mark end)
    verdicts = marked |> Enum.chunk_every(@scan) |> Enum.flat_map(&scan(&1, 2))
    found = for {{row, mark}, {:secret, rule}} <- verdicts, do: {row, mark, rule}
    remember(project, found)

    counts = [
      {"domain", away},
      {"secret", length(before) + length(found)},
      {"unscreened", Enum.count(verdicts, &(elem(&1, 1) == :unscreened))}
    ]

    %{
      rows: for({{row, _mark}, :clean} <- verdicts, do: row),
      held: Map.new(Enum.reject(counts, fn {_reason, count} -> count == 0 end))
    }
  end

  defp remember(_project, []), do: :ok

  defp remember(project, found) do
    entries = for {row, mark, rule} <- found, do: %{fact_id: row["id"], mark: mark, rule: rule}

    Repo.insert_all(Held, entries,
      on_conflict: {:replace, [:mark, :rule]},
      conflict_target: [:fact_id]
    )

    Digests.changed(project.id)
  end

  @doc "The facts of `project` that the secret scan keeps on this machine, by ref, with its rule."
  @spec kept(Project.t()) :: [%{ref: String.t(), rule: String.t()}]
  def kept(%Project{id: id}) do
    Repo.all(
      from h in Held.known(),
        join: f in Fact,
        on: f.id == h.fact_id,
        where: f.project_id == ^id,
        order_by: [desc: f.inserted_at],
        select: %{ref: f.ref, rule: h.rule}
    )
  end

  # Each pair with `:clean`, `{:secret, rule}` or `:unscreened`. A scan that was cut short runs
  # again on each half.
  defp scan([], _left), do: []

  defp scan(pairs, left) do
    texts = for {row, _mark} <- pairs, do: Enum.map(words(row), &[&1, @between])
    texts = Enum.map(texts, &IO.iodata_to_binary/1)

    case Secrets.screen(Enum.join(texts)) do
      :clean ->
        Enum.map(pairs, &{&1, :clean})

      {:found, findings} ->
        {spans, _end} =
          Enum.map_reduce(texts, 0, fn text, from ->
            to = from + length(String.to_charlist(text))
            {{from, to}, to}
          end)

        for {pair, {from, to}} <- Enum.zip(pairs, spans) do
          rules =
            for hit <- findings,
                hit.start < to and hit.start + hit.length > from,
                uniq: true,
                do: hit.kind

          {pair, if(rules == [], do: :clean, else: {:secret, Enum.join(rules, ", ")})}
        end

      {:error, {:unfinished, _why}} when left > 0 and length(pairs) > 1 ->
        {one, other} = Enum.split(pairs, div(length(pairs), 2))
        scan(one, left - 1) ++ scan(other, left - 1)

      {:error, _why} ->
        Enum.map(pairs, &{&1, :unscreened})
    end
  end

  # Every text of a row that a person or an agent wrote.
  defp words(row) do
    row
    |> Map.take(~w(subject object was value by sources kinds))
    |> Map.put("qualifiers", row["life"]["qualifiers"])
    |> leaves()
  end

  defp leaves(text) when is_binary(text), do: [text]
  defp leaves(list) when is_list(list), do: Enum.flat_map(list, &leaves/1)

  defp leaves(map) when is_map(map),
    do: Enum.flat_map(map, fn {key, value} -> [key | leaves(value)] end)

  defp leaves(_other), do: []

  @doc """
  Takes in `rows` that `machine`, the name of a linked machine, exported from the
  same project. The order of rows and of calls does not matter, and a second time
  changes nothing. A fact keeps its ref, but for one that another fact has here: then it
  gets a new one.

  It writes in short transactions, so an error can leave a part of the rows written.
  The next run finds the rest. Each transaction that wrote something leaves one
  receipt and one `{:ledger_changed, notice}` on `facts:global` and on the project's
  topic. One that changes nothing leaves neither. No card, question or wake comes
  from it.
  """
  @spec import(Project.t(), String.t(), [row()]) :: {:ok, outcome()} | {:error, String.t()}
  def import(%Project{} = project, machine, rows) when is_binary(machine) and is_list(rows),
    do: project |> Intake.run(machine, rows) |> tap(fn _done -> Digests.changed(project.id) end)

  @doc """
  Lets all count that linked machines said and that waited for the owner, once they turned
  "Linked facts count as confirmed" on. What could not be written goes on waiting, and the log
  says why.
  """
  @spec let_in(Ontic.Ledger.actor()) :: :ok
  def let_in(actor) do
    waiting =
      Repo.all(
        from s in Said,
          join: f in Fact,
          on: f.id == s.fact_id,
          join: p in Project,
          on: p.id == f.project_id,
          select: {p, s.fact_id}
      )

    for {project, ids} <- Enum.group_by(waiting, &elem(&1, 0), &elem(&1, 1)),
        ids <- Enum.chunk_every(ids, @scan) do
      reason = "Let what linked machines said of #{project.name} count"

      with {:error, why} <- let_in(actor, project, ids, reason),
           do: Logger.warning("Facts of linked machines go on waiting: #{inspect(why)}")
    end

    :ok
  end

  @doc "The same for the facts `ids` of `project`, also while the switch is off."
  @spec let_in(Ontic.Ledger.actor(), Project.t(), [String.t()], String.t()) ::
          :ok | {:error, term()}
  def let_in(actor, project, ids, reason),
    do:
      actor |> Intake.let_in(project, ids, reason) |> tap(fn _ -> Digests.changed(project.id) end)
end
