defmodule Ontic.Ontology.ConflictsTest do
  # Conflicts stay true to the facts (ontic.ontology.req.conflicts_name_standing_facts):
  # after every write, each fact reading conflict is named by an open
  # conflict, each open conflict names two facts that stand, and each open
  # conflict has its one open item.
  use Ontic.DataCase, async: true

  @moduletag :ontology

  import Ontic.ToolsHelpers, only: [clean_secrets: 1, seed!: 0, session!: 2]

  alias Ontic.{Ontology, Pending}
  alias Ontic.Ontology.{Conflict, Fact, FactSource}

  setup :clean_secrets

  setup do
    seeded = seed!()

    {:ok, _} =
      Ontology.propose_link_kind(:owner, %{
        key: "poll_interval_conflicts",
        label: "poll interval",
        object: :value,
        cardinality: :one
      })

    session = session!(seeded.pm, %{turn: 3})
    pm = {:agent, seeded.pm.id, session.id, 3}
    %{triage: seeded.triage, pm: pm}
  end

  defp poll!(actor, triage, value) do
    {:ok, %{fact: fact}} =
      Ontology.assert(actor, %{
        subject_id: triage.node_id,
        predicate: "poll_interval_conflicts",
        value: value,
        project_id: triage.id
      })

    fact
  end

  defp open_conflicts, do: Repo.all(from c in Conflict, where: c.status == :open)

  defp between(a, b) do
    Enum.find(open_conflicts(), &(Enum.sort(Conflict.fact_ids(&1)) == Enum.sort([a.id, b.id])))
  end

  defp status(fact), do: Repo.get!(Fact, fact.id).status

  # The side of `conflict` that names `fact`.
  defp side(%Conflict{fact_a_id: id}, %Fact{id: id}), do: :a
  defp side(%Conflict{fact_b_id: id}, %Fact{id: id}), do: :b

  defp assert_conflicts_true! do
    open = open_conflicts()
    named = open |> Enum.flat_map(&Conflict.fact_ids/1) |> MapSet.new()

    in_conflict =
      Repo.all(
        from f in Fact, where: f.status == :conflict and is_nil(f.retired_at), select: f.id
      )

    assert Enum.reject(in_conflict, &MapSet.member?(named, &1)) == []

    for conflict <- open,
        id <- Conflict.fact_ids(conflict),
        do: assert(Fact.standing?(Repo.get!(Fact, id)))

    items = Pending.list_open(DateTime.utc_now(), kind: :conflict)

    assert items |> Enum.map(& &1.refs["conflict_id"]) |> Enum.sort() ==
             open |> Enum.map(& &1.id) |> Enum.sort()
  end

  @tag spec: "ontic.ontology.req.conflicts_name_standing_facts"
  @tag spec: "ontic.ontology.scn.third_value_after_keep_both"
  @tag spec: "ontic.ontology.scn.keep_older_after_keep_both"
  @tag spec: "ontic.ontology.req.single_valued_disagreement_conflicts"
  test "a third value after Keep both conflicts with each, keeping older settles both, and Undo restores them",
       ctx do
    thirty = poll!(ctx.pm, ctx.triage, "30 seconds")
    sixty = poll!(ctx.pm, ctx.triage, "60 seconds")
    {:ok, _} = Ontology.resolve_conflict(:owner, between(thirty, sixty).id, :both)
    assert {status(thirty), status(sixty)} == {:current, :current}
    assert_conflicts_true!()

    ninety = poll!(ctx.pm, ctx.triage, "90 seconds")
    assert Enum.map([thirty, sixty, ninety], &status/1) == [:conflict, :conflict, :conflict]
    assert between(ninety, thirty) && between(ninety, sixty)
    before = open_conflicts() |> Enum.map(& &1.id) |> Enum.sort()
    assert_conflicts_true!()

    # Keeping a kept value over the third resolves both conflicts; Undo restores both.
    keep_thirty = between(ninety, thirty)
    [item] = Pending.open_for(:conflict, "conflict_id", keep_thirty.id)
    {:ok, _} = Ontology.resolve_conflict(:owner, keep_thirty.id, side(keep_thirty, thirty))
    assert Repo.get!(Fact, ninety.id).replaced_by_id == thirty.id
    assert {status(thirty), status(sixty)} == {:current, :current}
    assert open_conflicts() == []
    assert_conflicts_true!()

    assert {:ok, _} = Ontology.undo(:owner, Pending.get(item.id).settled_change_id)
    assert open_conflicts() |> Enum.map(& &1.id) |> Enum.sort() == before
    assert Enum.map([thirty, sixty, ninety], &status/1) == [:conflict, :conflict, :conflict]
    assert_conflicts_true!()

    # Keeping the third value replaces thirty and leaves sixty vs ninety open until resolved.
    keep_ninety = between(ninety, thirty)
    {:ok, _} = Ontology.resolve_conflict(:owner, keep_ninety.id, side(keep_ninety, ninety))
    assert Repo.get!(Fact, thirty.id).replaced_by_id == ninety.id
    assert {status(sixty), status(ninety)} == {:conflict, :conflict}
    assert_conflicts_true!()

    {:ok, _} = Ontology.resolve_conflict(:owner, between(ninety, sixty).id, :both)
    assert {status(sixty), status(ninety)} == {:current, :current}
    assert open_conflicts() == []
    assert_conflicts_true!()
  end

  @tag spec: "ontic.ontology.req.conflicts_name_standing_facts"
  @tag spec: "ontic.ontology.scn.replace_hands_conflict_over"
  @tag spec: "ontic.ontology.scn.correct_settles_conflict"
  @tag spec: "ontic.ontology.req.correct_retires_and_keeps_sources"
  test "replace hands a conflict over and correct settles it with Undo restoring both sides",
       ctx do
    thirty = poll!(ctx.pm, ctx.triage, "30 seconds")
    sixty = poll!(ctx.pm, ctx.triage, "60 seconds")
    old = between(thirty, sixty)

    {:ok, %{fact: seventy_five}} =
      Ontology.replace(ctx.pm, thirty.id, %{value: "75 seconds"}, %{
        kind: :slack_message,
        locator: %{"channel" => "C07TRIAGE", "ts" => "1795168800.000300"}
      })

    assert %Conflict{status: :resolved, resolution: :kept_b} = Repo.get!(Conflict, old.id)
    conflict = between(seventy_five, sixty)
    assert conflict
    assert {status(seventy_five), status(sixty)} == {:conflict, :conflict}
    assert_conflicts_true!()

    [item] = Pending.open_for(:conflict, "conflict_id", conflict.id)
    {:ok, %{fact: corrected}} = Ontology.correct(:owner, sixty.id, %{value: "45 seconds"})

    assert %Fact{status: :current, review: :confirmed} = Repo.get!(Fact, corrected.id)
    assert %Fact{status: :replaced, replaced_by_id: by} = Repo.get!(Fact, seventy_five.id)
    assert by == corrected.id
    assert %Conflict{status: :resolved} = Repo.get!(Conflict, conflict.id)
    assert %{status: :settled, receipt: "Corrected to 45 seconds" <> _} = Pending.get(item.id)
    assert_conflicts_true!()

    change = Pending.get(item.id).settled_change_id
    assert {:ok, _} = Ontology.undo(:owner, change)
    assert {status(seventy_five), status(sixty)} == {:conflict, :conflict}
    assert %Conflict{status: :open} = Repo.get!(Conflict, conflict.id)
    assert %{status: :open} = Pending.get(item.id)
    refute Fact.standing?(Repo.get!(Fact, corrected.id))
    assert_conflicts_true!()
  end

  ## Combine

  defp slack(ts),
    do: %{kind: :slack_message, locator: %{channel: "C07TRIAGE", ts: ts}, excerpt: "poll #{ts}"}

  defp cited(fact) do
    Repo.all(from fs in FactSource, where: fs.fact_id == ^fact.id, select: fs.source_id)
  end

  @tag spec: "ontic.ontology.req.combine_conflict"
  @tag spec: "ontic.ontology.scn.combine_conflict"
  @tag spec: "ontic.ontology.req.conflicts_name_standing_facts"
  test "Combine writes one confirmed value citing both sides' sources, and Undo puts both back",
       ctx do
    at = %{
      subject_id: ctx.triage.node_id,
      predicate: "poll_interval_conflicts",
      project_id: ctx.triage.id
    }

    {:ok, %{fact: thirty}} =
      Ontology.assert(
        ctx.pm,
        Map.merge(at, %{
          value: "30 seconds",
          valid_from: ~U[2026-11-01 00:00:00Z],
          sources: [slack("1.1")]
        })
      )

    {:ok, %{fact: sixty}} =
      Ontology.assert(
        ctx.pm,
        Map.merge(at, %{
          value: "60 seconds",
          valid_from: ~U[2026-11-05 00:00:00Z],
          sources: [slack("1.2")]
        })
      )

    # 30 seconds cites the second message too, so the two sides share it
    # and the turn.
    {:ok, %{outcome: :merged}} =
      Ontology.assert(ctx.pm, Map.merge(at, %{value: "30 seconds", sources: [slack("1.2")]}))

    conflict = between(thirty, sixty)
    [item] = Pending.open_for(:conflict, "conflict_id", conflict.id)
    union = Enum.uniq(cited(thirty) ++ cited(sixty))
    assert length(union) == 3

    before = Repo.aggregate(Ontic.Ledger.Change, :count)
    assert {:error, :owner_only} = Ontology.combine(ctx.pm, conflict.id, "45 seconds")
    assert {:error, :blank} = Ontology.combine(:owner, conflict.id, "  ")
    assert Repo.aggregate(Ontic.Ledger.Change, :count) == before

    {:ok, %{fact: combined}} = Ontology.combine(:owner, conflict.id, "30 seconds, 60 at peak")

    assert %Fact{review: :confirmed, status: :current, value: "30 seconds, 60 at peak"} =
             combined

    assert DateTime.compare(combined.valid_from, ~U[2026-11-05 00:00:00Z]) == :eq
    assert Enum.sort(cited(combined)) == Enum.sort(union)

    for side <- [thirty, sixty] do
      assert %Fact{status: :replaced, replaced_by_id: by} = Repo.get!(Fact, side.id)
      assert by == combined.id
    end

    assert %Conflict{status: :resolved, resolution: :combined} = Repo.get!(Conflict, conflict.id)

    assert %{status: :settled, receipt: "Combined into 30 seconds, 60 at peak" <> _} =
             Pending.get(item.id)

    assert_conflicts_true!()
    assert {:error, :resolved} = Ontology.combine(:owner, conflict.id, "90 seconds")

    assert {:ok, _} = Ontology.undo(:owner, Pending.get(item.id).settled_change_id)
    assert Repo.get!(Fact, combined.id).retired_at
    assert {status(thirty), status(sixty)} == {:conflict, :conflict}
    assert %Conflict{status: :open} = Repo.get!(Conflict, conflict.id)
    assert Pending.get(item.id).status == :open
    assert_conflicts_true!()
  end
end
