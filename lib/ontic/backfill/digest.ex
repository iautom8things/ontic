defmodule Ontic.Backfill.Digest do
  @moduledoc """
  What a run did, for the owner (ontic.backfill.digest_contents). Once every
  chunk has finished and the merge ran, Consolidate writes exactly one
  `digest` pending item for the run (`consolidate/1`), with:

    * fact counts per source and in all;
    * the facts that read replaced and the conflicts the run opened;
    * each near-duplicate pair (`Ontic.Backfill.Audit`) and each proposed
      node merge, a pair of same-kind nodes on the near-match review list,
      as a proposed merge. A pair counts when either node is one the run
      wrote facts about or one of the run's project, and both are nodes a
      session of the run's domain can read: a pair across domains is never
      proposed, since which domain a shared person belongs to is the owner's
      call;
    * the equivalences the merge applied, into value facts and into node
      names alike;
    * the candidates the merge skipped, counted by the reason it noted, so
      a value held back from a personal node shows here;
    * the secrets left out or redacted: every archive candidate the screen
      refused and every other candidate it redacted;
    * chunk coverage, archive chunks done of archive chunks total with
      their token counts, and each source's status. A chunk that did not
      finish counts against it; an empty archive file's marker
      (`Ontic.Backfill.marker?/1`) counts nowhere.

  Consolidate only proposes node merges (04c boundary 2): it changes no node
  and no fact, and it runs once per run. A Retry after the run finished
  clears finished_at; when the retried chunk finishes, Consolidate writes
  the digest again as a new item and settles the run's previous one, so the
  run keeps one open digest item that counts every chunk. A later pass
  (`Ontic.Backfill.continue/2`) ends the same way, unless it added
  nothing: a later pass whose chunks all finished done with no candidate
  leaves the digest item of the passes before it as it was and finishes
  the run with a calm reason, so a refresh that found nothing new opens no
  item. The item's
  summary carries counts and no fact text, since agents read pending items;
  Handover reads those counts and resolves the proposed pairs against live rows. A Thumbs up settles the item and leaves every
  fact unreviewed (ontic.backfill.digest_settles_only_itself).
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Ledger, Ontology, Pending, Repo}
  alias Ontic.Backfill.{Audit, Candidate, Chunk, Merge, Run}
  alias Ontic.Ontology.{Conflict, Fact, Node}
  alias Ontic.Projects.Project

  @build_timeout to_timeout(minute: 10)

  @doc """
  The run's counts: live candidates and facts per chunk source, the facts
  in all, and the secrets left out or redacted. Facts count only the
  candidates the merge placed, whose fact cites their source
  (`Ontic.Backfill.Merge.placed/1`).
  """
  @spec counts(Run.t()) :: map()
  def counts(%Run{} = run), do: counts(run, Merge.placed(run))

  defp counts(%Run{id: id}, placed) do
    live =
      from c in Candidate,
        join: k in Chunk,
        on: k.id == c.chunk_id,
        where: c.run_id == ^id and c.attempt == k.attempts

    candidates =
      Repo.all(from [c, k] in live, group_by: k.source, select: {k.source, count(c.id)})
      |> Map.new()

    facts =
      placed
      |> Enum.group_by(fn {_c, source} -> source end, fn {c, _source} -> c.fact_id end)
      |> Map.new(fn {source, ids} -> {source, ids |> Enum.uniq() |> length()} end)

    total = placed |> fact_ids() |> length()

    redacted = Repo.one(from [c, _k] in live, where: c.redacted, select: count(c.id))

    refused =
      Repo.one(from k in Chunk, where: k.run_id == ^id, select: coalesce(sum(k.refused), 0))

    %{candidates: candidates, facts: facts, total_facts: total, secrets: redacted + refused}
  end

  @doc "The run's digest, read whole, values included."
  @spec build(Run.t()) :: map()
  def build(%Run{} = run) do
    placed = Merge.placed(run)
    counts = counts(run, placed)
    fact_ids = fact_ids(placed)
    facts = Repo.all(from f in Fact, where: f.id in ^fact_ids, order_by: [asc: f.inserted_at])
    by_id = Map.new(facts, &{&1.id, &1})
    audit = Audit.run(run.project_id)

    chunks =
      from(c in Chunk,
        where: c.run_id == ^run.id,
        order_by: [asc: c.source, asc: c.n],
        select: map(c, [:source, :n, :status, :target, :record_count, :token_count])
      )
      |> Ontic.Backfill.marker_flag()
      |> Repo.all()

    {archive, sources} =
      chunks
      |> Enum.reject(&Ontic.Backfill.marker?/1)
      |> Enum.split_with(&(&1.source == :archive))

    done = Enum.filter(archive, &(&1.status == :done))

    %{
      run_id: run.id,
      facts: counts.total_facts,
      per_source: counts.facts,
      replaced: for(f <- facts, f.status == :replaced, do: brief(f)),
      conflicts:
        Repo.all(
          from c in Conflict,
            where: c.status == :open and (c.fact_a_id in ^fact_ids or c.fact_b_id in ^fact_ids),
            order_by: [asc: c.inserted_at]
        )
        |> Enum.map(
          &%{id: &1.id, a: brief(fact(by_id, &1.fact_a_id)), b: brief(fact(by_id, &1.fact_b_id))}
        ),
      near_duplicates:
        Enum.map(audit.near_duplicates, fn pair ->
          %{
            a: brief(fact(by_id, pair.a)),
            b: brief(fact(by_id, pair.b)),
            similarity: pair.similarity
          }
        end),
      node_merges: node_merges(run, fact_ids),
      equivalences: equivalences(placed),
      skipped: skipped(run),
      exact_duplicates: length(audit.exact_duplicates),
      unapproved_predicates: length(audit.unapproved_predicates),
      secrets: counts.secrets,
      coverage: %{
        done: length(done),
        total: length(archive),
        tokens_done: done |> Enum.map(& &1.token_count) |> Enum.sum(),
        tokens_total: archive |> Enum.map(& &1.token_count) |> Enum.sum(),
        chunks: Enum.map(archive, &%{n: &1.n, status: &1.status, tokens: &1.token_count})
      },
      sources:
        Enum.map(
          sources,
          &%{source: &1.source, target: &1.target, status: &1.status, items: &1.record_count}
        )
    }
  end

  defp fact_ids(placed), do: placed |> Enum.map(fn {c, _source} -> c.fact_id end) |> Enum.uniq()

  defp fact(by_id, id), do: Map.get(by_id, id) || Repo.get(Fact, id)

  defp brief(nil), do: nil

  defp brief(%Fact{} = f),
    do: %{id: f.id, ref: f.ref, predicate: f.predicate, value: f.value_text, status: f.status}

  # Pairs of same-kind nodes on the near-match review list that touch the
  # run, within the run's domain. A personal session reads work nodes too,
  # so both nodes must also sit in one domain: a pair across domains is
  # never proposed.
  defp node_merges(run, fact_ids) do
    touched =
      Repo.all(
        from f in Fact,
          where: f.id in ^fact_ids,
          select: [f.subject_id, f.object_node_id]
      )
      |> List.flatten()
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    domain = Repo.one!(from p in Project, where: p.id == ^run.project_id, select: p.domain)

    pairs = Ontology.near_matches(project_id: run.project_id, touched_ids: touched)

    work = work_nodes(for %{a: a, b: b} <- pairs, node <- [a, b], uniq: true, do: node.id)
    work? = &MapSet.member?(work, &1.id)

    for %{a: a, b: b, similarity: s} <- pairs,
        work?.(a) == work?.(b) and (domain == :personal or work?.(a)) do
      %{
        kind: a.kind_key,
        a: %{id: a.id, name: a.name},
        b: %{id: b.id, name: b.name},
        similarity: Float.round(s, 2)
      }
    end
  end

  # The nodes among `ids` a work session reads, in one query: a standing
  # node of the work domain whose project, if it has one, is work too, the
  # rule `Ontic.Ontology.get/2` applies for `as: {:agent, :work}`.
  defp work_nodes([]), do: MapSet.new()

  defp work_nodes(ids) do
    Repo.all(
      from n in Node,
        left_join: p in Project,
        on: p.id == n.project_id,
        where:
          n.id in ^ids and is_nil(n.retired_at) and n.domain == :work and
            (is_nil(p.id) or p.domain == :work),
        select: n.id
    )
    |> MapSet.new()
  end

  # Each value the merge folded into a fact, or into the name of the node a
  # fact links to, by a declared equivalence, not by case or spacing alone.
  defp equivalences(placed) do
    ids = Enum.map(placed, fn {c, _source} -> c.id end)

    Repo.all(
      from c in Candidate,
        join: f in Fact,
        on: f.id == c.fact_id,
        left_join: n in Node,
        on: n.id == f.object_node_id,
        where: c.id in ^ids and (not is_nil(f.value_text) or not is_nil(n.id)),
        select: {c.id, c.value, f.id, f.ref, coalesce(f.value_text, n.name)}
    )
    |> Enum.reject(fn {_c, value, _f, _ref, text} -> Merge.norm(value) == Merge.norm(text) end)
    |> Enum.uniq_by(fn {_c, value, f, _ref, _text} -> {Merge.norm(value), f} end)
    |> Enum.map(fn {c, value, f, ref, text} ->
      %{candidate_id: c, value: value, fact_id: f, ref: ref, folded_into: text}
    end)
  end

  # The run's live candidates the merge skipped, counted by its note, most
  # first.
  defp skipped(%Run{id: id}) do
    Repo.all(
      from c in Candidate,
        join: k in Chunk,
        on: k.id == c.chunk_id,
        where: c.run_id == ^id and c.status == :skipped and c.attempt == k.attempts,
        group_by: c.note,
        select: %{note: c.note, count: count(c.id)}
    )
    |> Enum.sort_by(&{-&1.count, &1.note})
  end

  @doc """
  Consolidate: writes the run's one digest item, proposes node merges in it
  and marks the run done with its finished_at, in one change by the run. A
  digest item the run already has is settled as replaced by the new one,
  after a Retry or a later pass. A finished run writes nothing and
  answers `{:ok, :already}`. A run with a chunk still to finish, or with
  candidates the merge has yet to read (`Ontic.Backfill.Merge.pending?/1`),
  writes nothing and answers `{:ok, :open}`, since that chunk's end or the
  merge still to run enqueues Consolidate again. A run whose next pass is
  starting writes nothing and answers `{:ok, :open}` too: that pass ends in
  Consolidate.

  The digest is read before the change opens, since its searches for near
  duplicates outlast a transaction's time limit on a big run. It is read
  again inside the change only when the run was written in between.
  """
  @spec consolidate(Run.t()) :: {:ok, Pending.Item.t() | :already | :open | :quiet}
  def consolidate(%Run{} = run) do
    project = Repo.get!(Project, run.project_id)
    read = Repo.get!(Run, run.id)

    digest =
      if outcome(read) == :write,
        do: Repo.checkout(fn -> build(read) end, timeout: @build_timeout)

    {:ok, {_change, result}} =
      Ledger.transact(
        {:backfill, run.id},
        "Wrote the backfill digest for #{project.name}",
        fn change ->
          Repo.advisory_lock!("backfill_digest:" <> run.id)

          run = Repo.get!(Run, run.id)

          case outcome(run) do
            :quiet ->
              {:ok, quiet!(run)}

            :write ->
              current? = digest != nil and run.updated_at == read.updated_at
              {:ok, write!(change, project, run, if(current?, do: digest, else: build(run)))}

            unwritten ->
              {:ok, unwritten}
          end
        end
      )

    {:ok, result}
  end

  defp outcome(run) do
    cond do
      run.status == :starting -> :open
      run.finished_at -> :already
      open_chunks?(run) or Merge.pending?(run) -> :open
      quiet_pass?(run) -> :quiet
      true -> :write
    end
  end

  defp write!(change, project, run, digest) do
    now = DateTime.utc_now()

    if previous = run.digest_item_id && Pending.get(run.digest_item_id),
      do: Pending.settle!(change, previous, "Replaced by a newer digest.")

    item =
      Pending.open!({:backfill, run.id}, %{
        kind: :digest,
        summary: summary(project, digest),
        refs: refs(digest),
        offers: ["thumbs_up"],
        project_id: project.id
      })

    run
    |> Ecto.Changeset.change(
      consolidated_at: run.consolidated_at || now,
      digest_item_id: item.id,
      status: :done,
      finished_at: now,
      reason: nil
    )
    |> Repo.update!()

    item
  end

  @quiet "This pass found nothing new to add, so the last digest stands."

  # A later pass that added nothing: the digest predates the pass, and
  # every chunk that changed since the digest was written is new since
  # then, finished done and holds no live candidate. A failed chunk always
  # predates the digest its pass wrote, so its Retry writes a new one, as
  # does a pass with no chunk at all.
  defp quiet_pass?(%Run{digest_item_id: nil}), do: false

  defp quiet_pass?(%Run{} = run) do
    case Pending.get(run.digest_item_id) do
      %Pending.Item{inserted_at: at} ->
        changed =
          if DateTime.before?(at, run.started_at), do: changed_since(run, at), else: []

        ids = Enum.map(changed, &elem(&1, 0))

        changed != [] and
          Enum.all?(changed, fn {_id, status, inserted_at} ->
            status == :done and not DateTime.before?(inserted_at, at)
          end) and
          not Repo.exists?(
            from c in Candidate,
              join: k in Chunk,
              on: k.id == c.chunk_id,
              where: c.chunk_id in ^ids and c.attempt == k.attempts
          )

      _ ->
        false
    end
  end

  defp changed_since(run, at) do
    Repo.all(
      from k in Chunk,
        where: k.run_id == ^run.id and k.updated_at >= ^at,
        select: {k.id, k.status, k.inserted_at}
    )
  end

  defp quiet!(run) do
    run
    |> Ecto.Changeset.change(status: :done, finished_at: DateTime.utc_now(), reason: @quiet)
    |> Repo.update!()

    :quiet
  end

  defp open_chunks?(%Run{id: id}),
    do: Repo.exists?(from c in Chunk, where: c.run_id == ^id and c.status not in [:done, :failed])

  # What the backfill did, with what needs them second so a cut-off row still
  # shows it. Zero counts stay out.
  defp summary(project, d) do
    merges = length(d.near_duplicates) + length(d.node_merges)
    skipped = d.skipped |> Enum.map(& &1.count) |> Enum.sum()

    [
      "The #{project.name} backfill wrote #{d.facts} #{plural(d.facts, "fact")}.",
      review_sentence(
        counted(length(d.conflicts), "conflict") ++ counted(merges, "proposed merge")
      ),
      sources_sentence(d.per_source),
      did_sentence(
        counted(length(d.replaced), "older fact", "replaced") ++
          counted(skipped, "candidate fact", "skipped") ++
          counted(d.secrets, "secret", "left out")
      ),
      coverage_sentence(d.coverage)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  defp counted(0, _noun), do: []
  defp counted(n, noun), do: [{n, "#{n} #{plural(n, noun)}"}]
  defp counted(0, _noun, _verb), do: []
  defp counted(n, noun, verb), do: ["#{verb} #{n} #{plural(n, noun)}"]

  defp review_sentence([]), do: nil
  defp review_sentence([{1, one}]), do: "#{one} needs your review."
  defp review_sentence(parts), do: "#{and_join(Enum.map(parts, &elem(&1, 1)))} need your review."

  defp sources_sentence(per_source) when map_size(per_source) == 0, do: nil

  defp sources_sentence(per_source) do
    by_source =
      per_source
      |> Enum.sort_by(fn {source, n} -> {-n, label(source)} end)
      |> Enum.map_join(", ", fn {source, n} -> "#{label(source)} #{n}" end)

    "By source: #{by_source}."
  end

  defp did_sentence([]), do: nil
  defp did_sentence(clauses), do: "It #{and_join(clauses)}."

  defp coverage_sentence(%{total: total}) when total in [0, nil], do: nil

  defp coverage_sentence(%{done: done, total: total}),
    do: "It read #{done} of #{total} archive #{plural(total, "part")}."

  defp and_join([one]), do: one
  defp and_join(many), do: Enum.join(Enum.drop(many, -1), ", ") <> " and " <> List.last(many)

  defp label(:archive), do: "archive"
  defp label(:slack), do: "Slack"
  defp label(:jira), do: "Jira"
  defp label(:bw), do: "bw"
  defp label(:artifacts), do: "artifacts"

  defp plural(1, word), do: word
  defp plural(_n, word), do: word <> "s"

  defp refs(d) do
    %{
      "backfill_run_id" => d.run_id,
      "facts" => d.facts,
      "per_source" => Map.new(d.per_source, fn {k, v} -> {to_string(k), v} end),
      "replaced_fact_ids" => Enum.map(d.replaced, & &1.id),
      "conflict_ids" => Enum.map(d.conflicts, & &1.id),
      "near_duplicates" =>
        Enum.map(d.near_duplicates, &[&1.a && &1.a.id, &1.b && &1.b.id, &1.similarity]),
      "node_merges" => Enum.map(d.node_merges, &[&1.a.id, &1.b.id, &1.similarity]),
      "equivalences" => Enum.map(d.equivalences, &[&1.candidate_id, &1.fact_id]),
      "skipped" => d.skipped |> Enum.map(& &1.count) |> Enum.sum(),
      "secrets" => d.secrets,
      "coverage" =>
        Map.take(d.coverage, [:done, :total, :tokens_done, :tokens_total])
        |> Map.new(fn {k, v} -> {to_string(k), v} end)
    }
  end
end
