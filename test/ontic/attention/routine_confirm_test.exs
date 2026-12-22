Code.require_file("../backfill/backfill_helper.exs", __DIR__)

defmodule Ontic.Attention.RoutineConfirmTest do
  # The digest's batch confirm (ontic.attention.routine_confirm): which of
  # a backfill run's facts read routine, why the rest still need the owner,
  # and one ledger change Undo reverses.
  use Ontic.DataCase, async: true

  @moduletag :attention

  import Ontic.BackfillHelper

  alias Ontic.{Attention, Ledger, Ontology, Pending, Repo}
  alias Ontic.Backfill.Candidate
  alias Ontic.Ontology.{Fact, LinkKind, Node}
  alias Ontic.Pending.Item

  setup do
    s = fresh_project!()
    run = run!(s.triage)
    chunk = chunk!(run, :archive, 1, for(n <- 1..6, do: {"u#{n}", DateTime.utc_now()}))
    {:ok, s: s, run: run, chunk: chunk}
  end

  # A fact the run wrote: a person node in the project and a merged
  # candidate that landed in the fact.
  defp fact!(%{s: s, chunk: chunk}, n, change \\ %{}, node_change \\ %{}) do
    {:ok, node} =
      Ontology.create_node(:owner, %{kind: :person, name: "Zuri #{n}", project_id: s.triage.id})

    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "note",
        value: "value #{n}",
        project_id: s.triage.id
      })

    candidate = candidate!(chunk, "u#{n}", predicate: "note", value: "value #{n}")

    {:ok, {_change, fact}} =
      Ledger.transact(:owner, "Shape the fact for the test", fn _change ->
        Repo.update!(Ecto.Changeset.change(candidate, status: :merged, fact_id: fact.id))
        if node_change != %{}, do: Repo.update!(Ecto.Changeset.change(node, node_change))
        {:ok, fact |> Ecto.Changeset.change(change) |> Repo.update!()}
      end)

    fact
  end

  defp digest!(%{s: s, run: run}) do
    {:ok, {_change, item}} =
      Ledger.transact({:system, :test}, "Raised the digest", fn _change ->
        {:ok,
         Repo.insert!(%Item{
           kind: :digest,
           summary: "The backfill wrote 6 facts.",
           refs: %{"backfill_run_id" => run.id},
           project_id: s.triage.id
         })}
      end)

    item
  end

  defp review(fact), do: Repo.get!(Fact, fact.id).review

  @tag spec: "ontic.attention.routine_confirm"
  @tag spec: "ontic.attention.scn.routine_confirm"
  test "plain facts confirm in one change with Undo; conflicts, changes, new kinds and other domains wait",
       ctx do
    plain = [fact!(ctx, 1), fact!(ctx, 2)]
    conflict = fact!(ctx, 3, %{status: :conflict})
    changed = fact!(ctx, 4, %{agent_changed: true})
    proposed = "proposed_#{System.unique_integer([:positive])}"

    {:ok, _} =
      Ledger.transact({:system, :test}, "Propose a link kind", fn _change ->
        {:ok,
         Repo.insert!(%LinkKind{
           key: proposed,
           label: "proposed",
           cardinality: :many,
           object: :value,
           status: :proposed
         })}
      end)

    new_kind = fact!(ctx, 5, %{predicate: proposed})
    other_domain = fact!(ctx, 6, %{}, %{domain: :personal})
    held = [conflict, changed, new_kind, other_domain]
    digest = digest!(ctx)

    assert %{facts: facts, held: counts} = Attention.routine_facts(digest)
    assert Enum.sort(Enum.map(facts, & &1.id)) == Enum.sort(Enum.map(plain, & &1.id))
    assert counts == %{conflict: 1, changed: 1, new_kind: 1, domain: 1}

    assert {:ok, %{change_id: change_id, confirmed: 2}} = Attention.confirm_routine(digest.id)
    assert Enum.map(plain, &review/1) == [:confirmed, :confirmed]
    assert Enum.map(held, &review/1) == List.duplicate(:unreviewed, 4)
    # Thumbs up stays the digest's own decision.
    assert Pending.get(digest.id).status == :open
    assert %{facts: []} = Attention.routine_facts(digest.id)
    assert {:error, :nothing_routine} = Attention.confirm_routine(digest.id)

    assert :ok = Attention.undo(change_id)
    assert Enum.map(plain, &review/1) == [:unreviewed, :unreviewed]
  end

  @tag spec: "ontic.attention.routine_confirm"
  test "a run with no facts, a settled digest and another item kind confirm nothing", ctx do
    digest = digest!(ctx)
    assert Attention.routine_facts(digest) == %{facts: [], held: %{}}
    assert {:error, :nothing_routine} = Attention.confirm_routine(digest.id)

    fact!(ctx, 1)
    {:ok, _} = Pending.settle(:owner, digest.id)
    assert {:error, :settled} = Attention.confirm_routine(digest.id)
    assert Attention.routine_facts(Pending.get(digest.id)) == %{facts: [], held: %{}}
    assert Repo.aggregate(Candidate, :count) >= 1
    assert %Node{} = Repo.one(from n in Node, where: n.name == "Zuri 1")
  end
end
