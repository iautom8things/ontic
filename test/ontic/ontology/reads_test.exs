defmodule Ontic.Ontology.ReadsTest do
  # Agent reads at the Ontology read layer: no retired row and, for a work
  # session, no personal row; neighbors capped at 12 with whole kinds folded.
  # B2's visibility sweep repeats the first two over /mcp.
  use Ontic.DataCase, async: true

  @moduletag :ontology

  alias Ontic.{Ontology, Projects}
  alias Ontic.Ontology.{Fact, Node}

  setup do
    Ontology.Seeds.run!()

    {:ok, _} =
      Ontology.propose_link_kind(:owner, %{
        key: "poll_interval_reads",
        label: "poll interval",
        object: :value,
        cardinality: :one
      })

    triage = Projects.get_by_slug("triage")
    %{case_triage: Repo.get!(Node, triage.node_id), triage: triage}
  end

  defp node!(kind, name, domain) do
    {:ok, node} = Ontology.create_node(:owner, %{kind: kind, name: name, domain: domain})
    node
  end

  defp link!(subject, predicate, object) do
    {:ok, %{fact: fact}} =
      Ontology.assert({:system, :fixture}, %{
        subject_id: subject.id,
        predicate: predicate,
        object_id: object.id
      })

    fact
  end

  defp values(%{facts: facts}), do: Enum.map(facts, & &1.value)

  @tag skip: awaits(:search)
  @tag spec: "ontic.ontology.req.agent_reads_skip_retired"
  test "a corrected value and a retired node reach no agent read", %{case_triage: case_triage} do
    {:ok, %{fact: canary}} =
      Ontology.assert({:system, :fixture}, %{
        subject_id: case_triage.id,
        predicate: "poll_interval_reads",
        value: "CANARY-CORRECTED"
      })

    {:ok, %{fact: fixed}} = Ontology.correct(:owner, canary.id, %{value: "60 seconds"})
    gone = node!(:person, "Retired Person", :work)
    link!(gone, "stakeholder_of", case_triage)
    {:ok, _} = Ontology.retire_node(:owner, gone.id)

    for scope <- [{:agent, :work}, {:agent, :personal}] do
      reads = [
        Ontology.search("CANARY", as: scope),
        Ontology.search("Retired Person", as: scope),
        Ontology.facts_for(case_triage.id, as: scope),
        Ontology.neighbors(case_triage.id, as: scope),
        Ontology.get(canary.ref, as: scope),
        Ontology.get(gone.id, as: scope),
        Ontology.explain(canary.ref, as: scope),
        Ontology.explain(fixed.ref, as: scope)
      ]

      refute inspect(reads, limit: :infinity) =~ "CANARY-CORRECTED"
      refute inspect(reads, limit: :infinity) =~ "Retired Person"
      assert Ontology.explain(canary.ref, as: scope) == {:error, :unknown_fact}
      assert {:ok, %{fact: %Fact{value: "60 seconds"}}} = Ontology.explain(fixed.ref, as: scope)
    end

    # The owner's pages still read the history.
    assert {:ok, %{fact: %Fact{value: "CANARY-CORRECTED"}}} =
             Ontology.explain(canary.ref, as: :owner)
  end

  @tag skip: awaits(:search)
  @tag spec: "ontic.ontology.req.work_sessions_never_read_personal"
  test "a work session reads nothing personal, and a personal one reads both", ctx do
    {:ok, cedar} = Projects.create(:owner, %{name: "Cedar UI redesign", domain: :personal})
    cedar_node = Repo.get!(Node, cedar.node_id)
    decision = node!(:decision, "Redesign the nav rail", :personal)
    person = node!(:person, "Owner", :work)

    link!(decision, "belongs_to", cedar_node)
    link!(person, "stakeholder_of", cedar_node)
    link!(person, "stakeholder_of", ctx.case_triage)

    {:ok, _} =
      Ontology.assert({:system, :fixture}, %{
        subject_id: decision.id,
        predicate: "note",
        value: "the redesign ships after triage",
        project_id: cedar.id
      })

    work = [
      Ontology.search("redesign", as: {:agent, :work}),
      Ontology.neighbors(person.id, as: {:agent, :work})
    ]

    refute inspect(work, limit: :infinity) =~ "redesign"

    assert [%{node: %Node{name: "Support triage"}}] =
             Ontology.neighbors(person.id, as: {:agent, :work})

    %{nodes: nodes} = chief = Ontology.search("redesign", as: {:agent, :personal})
    assert "Cedar UI redesign" in Enum.map(nodes, & &1.name)
    assert "the redesign ships after triage" in values(chief)
    assert length(Ontology.neighbors(person.id, as: {:agent, :personal})) == 2
  end
end
