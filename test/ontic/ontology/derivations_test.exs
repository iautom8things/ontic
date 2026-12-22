defmodule Ontic.Ontology.DerivationsTest do
  # JTMS-lite (ontic.ontology.req.derivations_review): a fact derived from
  # premises reads needs_review once one of them stops standing, whichever
  # write retired it, Undo of that write clears the flag, and Confirm
  # settles it without deleting a derivation row.
  use Ontic.DataCase, async: true

  @moduletag :ontology

  import Ecto.Query
  import Ontic.ToolsHelpers, only: [clean_secrets: 1, seed!: 0, session!: 2, ctx: 1]

  alias Ontic.{Ledger, Ontology, Projects, Tools}
  alias Ontic.Ontology.{Derivation, Fact}

  setup :clean_secrets

  setup do
    %{triage: triage, pm: pm} = seed!()
    %{triage: triage, pm: pm}
  end

  defp node!(triage, kind, name) do
    {:ok, node} = Ontology.create_node(:owner, %{kind: kind, name: name, project_id: triage.id})
    node
  end

  defp assert!(attrs, opts \\ []) do
    {:ok, %{fact: fact}} = Ontology.assert(:owner, attrs, opts)
    fact
  end

  defp derived!(triage, premise) do
    summary = node!(triage, "decision", "Summary of #{premise.ref}")

    assert!(%{
      subject_id: summary.id,
      predicate: "note",
      value: "follows from #{premise.ref}",
      project_id: triage.id,
      derived_from: [premise.ref]
    })
  end

  defp review(fact) do
    {:ok, %Fact{} = read} = Ontology.get(fact.ref, as: :owner)
    Map.take(read, [:needs_review, :derived_from])
  end

  defp change_named(reason),
    do: Repo.one!(from c in Ledger.Change, where: c.reason == ^reason, select: c.id)

  @tag spec: "ontic.ontology.req.derivations_review"
  test "unmerge restores each equal fact's own premises", %{triage: triage} do
    survivor = node!(triage, "artifact", "Runbook")
    loser = node!(triage, "artifact", "Guide")
    schedule = node!(triage, "artifact", "Schedule")
    original = assert!(%{subject_id: schedule.id, predicate: "note", value: "Hourly timer"})
    copied = assert!(%{subject_id: schedule.id, predicate: "note", value: "Hourly logs"})
    note = %{predicate: "note", value: "Runs hourly"}
    target = assert!(Map.merge(note, %{subject_id: survivor.id, derived_from: [original.ref]}))
    source = assert!(Map.merge(note, %{subject_id: loser.id, derived_from: [copied.ref]}))

    for _ <- 1..2 do
      assert {:ok, _} = Ontology.merge_nodes(:owner, survivor.id, loser.id)
      assert review(target).derived_from == Enum.sort([original.ref, copied.ref])
      assert {:ok, _} = Ontology.unmerge(:owner, loser.id)
      assert review(target).derived_from == [original.ref]
    end

    assert {:ok, _} = Ontology.retract(:owner, copied.id)
    refute review(target).needs_review
    assert review(source) == %{needs_review: true, derived_from: [copied.ref]}

    assert {:ok, _} = Ontology.retract(:owner, original.id)
    assert review(target).needs_review
  end

  @tag spec: "ontic.ontology.req.derivations_review"
  test "a premise replaced, lost in a conflict, retracted or merged away flags its derived fact",
       %{triage: triage} do
    ticket = node!(triage, "ticket", "Quokka migration")
    other = node!(triage, "ticket", "Numbat cleanup")
    runbook = node!(triage, "artifact", "Poller runbook")
    survivor = node!(triage, "person", "Zuri Yale")
    loser = node!(triage, "person", "Zuri Y.")

    replaced = assert!(%{subject_id: ticket.id, predicate: "status", value: "In review"})
    lost = assert!(%{subject_id: other.id, predicate: "status", value: "Open"})
    retracted = assert!(%{subject_id: runbook.id, predicate: "note", value: "Runs hourly"})
    merged = assert!(%{subject_id: loser.id, predicate: "relates_to", object_id: runbook.id})

    derived = for premise <- [replaced, lost, retracted, merged], do: derived!(triage, premise)

    for {fact, premise} <- Enum.zip(derived, [replaced, lost, retracted, merged]),
        do: assert(review(fact) == %{needs_review: false, derived_from: [premise.ref]})

    {:ok, _} = Ontology.replace(:owner, replaced.id, %{value: "Done"}, nil)

    {:ok, %{conflict: conflict}} =
      Ontology.assert(:owner, %{subject_id: other.id, predicate: "status", value: "Closed"})

    keep = if conflict.fact_a_id == lost.id, do: :b, else: :a
    {:ok, _} = Ontology.resolve_conflict(:owner, conflict.id, keep)
    {:ok, _} = Ontology.retract(:owner, retracted.id)
    {:ok, _} = Ontology.merge_nodes(:owner, survivor.id, loser.id)

    assert %Fact{end_reason: :conflict_lost} = Repo.get!(Fact, lost.id)
    assert %Fact{end_reason: :merged} = Repo.get!(Fact, merged.id)

    for {fact, premise} <- Enum.zip(derived, [replaced, lost, retracted, merged]) do
      assert %{needs_review: true} = review(fact)
      assert {:ok, %{changed_premises: [changed]}} = Ontology.explain(fact.ref, as: :owner)
      assert changed.ref == premise.ref
    end
  end

  @tag spec: "ontic.ontology.req.derivations_review"
  test "Undo of a retraction clears the flag, and Confirm settles it without deleting a row",
       %{triage: triage} do
    runbook = node!(triage, "artifact", "Poller runbook")
    premise = assert!(%{subject_id: runbook.id, predicate: "note", value: "Runs hourly"})
    derived = derived!(triage, premise)

    {:ok, _} = Ontology.retract(:owner, premise.id)
    assert %{needs_review: true} = review(derived)

    {:ok, _} = Ontology.undo(:owner, change_named("Retracted #{premise.ref}"))
    assert %{needs_review: false} = review(derived)

    {:ok, _} = Ontology.retract(:owner, premise.id, "wrong runbook")
    assert %{needs_review: true} = review(derived)
    assert [%Derivation{}] = Repo.all(Derivation.unsettled_changed([derived.id]))

    {:ok, _} = Ontology.confirm(:owner, derived.id)
    assert %{needs_review: false, derived_from: [ref]} = review(derived)
    assert ref == premise.ref

    assert [%Derivation{settled_at: %DateTime{}}] =
             Repo.all(from d in Derivation, where: d.derived_fact_id == ^derived.id)

    assert Repo.all(Derivation.unsettled_changed([derived.id])) == []

    {:ok, _} = Ontology.undo(:owner, change_named("Confirmed #{derived.ref}"))
    assert %{needs_review: true} = review(derived)
  end

  @tag spec: "ontic.ontology.req.derivations_review"
  test "the tools take derived_from, refuse a premise the session cannot see, and show the flag",
       %{triage: triage, pm: pm} do
    session = session!(pm, turn: 1)
    ctx = ctx(session)
    runbook = node!(triage, "artifact", "Poller runbook")
    premise = assert!(%{subject_id: runbook.id, predicate: "note", value: "Runs hourly"})

    {:ok, home} = Projects.create(:owner, %{name: "Home", domain: :personal})

    {:ok, dentist} =
      Ontology.create_node(:owner, %{kind: "note", name: "Dentist", project_id: home.id})

    personal = assert!(%{subject_id: dentist.id, predicate: "note", value: "Tuesday"})

    args = %{
      "subject_id" => runbook.id,
      "predicate" => "note",
      "value" => "Alert after two missed runs"
    }

    assert {:error, refused} =
             Tools.call(ctx, "ontology.assert", Map.put(args, "derived_from", [personal.ref]))

    assert refused =~ "no fact this session can see"
    refute Repo.exists?(from f in Fact, where: f.value_text == "Alert after two missed runs")

    assert {:ok, %{fact: %{ref: ref}}} =
             Tools.call(ctx, "ontology.assert", Map.put(args, "derived_from", [premise.ref]))

    assert {:ok, %{fact: %{needs_review: false, derived_from: [premise_ref]}}} =
             Tools.call(ctx, "ontology.get", %{"id" => ref})

    assert premise_ref == premise.ref

    {:ok, _} = Ontology.replace(:owner, premise.id, %{value: "Runs every 30 minutes"}, nil)

    assert {:ok, %{fact: %{needs_review: true}}} =
             Tools.call(ctx, "ontology.explain", %{"ref" => ref})
  end
end
