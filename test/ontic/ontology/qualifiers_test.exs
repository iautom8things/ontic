defmodule Ontic.Ontology.QualifiersTest do
  # Statement qualifiers: a closed list of flat strings, screened like a
  # value, kept out of object_key, set once, and carried by every write that
  # moves a statement.
  use Ontic.DataCase, async: true

  @moduletag :ontology

  alias Ontic.Ontology
  alias Ontic.Ontology.{Fact, FactSource}
  alias Ontic.Tools.Render

  setup do
    u = System.unique_integer([:positive])

    {:ok, zuri} =
      Ontology.create_node(:owner, %{kind: :person, name: "Zuri #{u}", domain: :work})

    {:ok, case_triage} =
      Ontology.create_node(:owner, %{kind: :project, name: "Case #{u}", domain: :work})

    {:ok, ticket} =
      Ontology.create_node(:owner, %{kind: :ticket, name: "bw-#{u}", domain: :work})

    %{zuri: zuri, case_triage: case_triage, ticket: ticket}
  end

  defp slack(ts), do: %{kind: :slack_message, locator: %{channel: "C07TRIAGE", ts: ts}}

  defp stakeholder(zuri, case_triage, extra) do
    Ontology.assert(
      :owner,
      Map.merge(
        %{subject_id: zuri.id, predicate: "stakeholder_of", object_id: case_triage.id},
        extra
      )
    )
  end

  @tag spec: "ontic.ontology.req.statement_qualifiers"
  test "qualifiers stay out of object_key, are set once, and an assert without them adds sources",
       %{zuri: zuri, case_triage: case_triage} do
    assert {:ok, %{fact: fact, outcome: :created}} =
             stakeholder(zuri, case_triage, %{
               qualifiers: %{role: " reviewer ", via: "#triage", note: ""},
               sources: [slack("1.1")]
             })

    assert fact.qualifiers == %{"role" => "reviewer", "via" => "#triage"}
    assert fact.object_key == "node:" <> case_triage.id

    # No qualifiers: the statement gains the source and keeps its qualifiers.
    assert {:ok, %{fact: same, outcome: :merged}} =
             stakeholder(zuri, case_triage, %{sources: [slack("1.2")]})

    assert same.id == fact.id
    assert Repo.reload!(same).qualifiers == fact.qualifiers
    assert Repo.aggregate(from(fs in FactSource, where: fs.fact_id == ^fact.id), :count) == 2

    # Other qualifiers are refused, and nothing is written.
    changes = Repo.aggregate(Ontic.Ledger.Change, :count)

    assert {:error, {:qualifiers_differ, ref}} =
             stakeholder(zuri, case_triage, %{
               qualifiers: %{"role" => "approver"},
               sources: [slack("1.3")]
             })

    assert ref == fact.ref
    assert Repo.aggregate(Ontic.Ledger.Change, :count) == changes
    assert Repo.aggregate(from(f in Fact, where: f.subject_id == ^zuri.id), :count) == 1

    assert {:error, {:unknown_qualifier, "confidence"}} =
             stakeholder(zuri, case_triage, %{qualifiers: %{confidence: "high"}})

    assert {:error, {:qualifier_too_long, "note"}} =
             stakeholder(zuri, case_triage, %{qualifiers: %{note: String.duplicate("a", 201)}})

    assert {:error, {:qualifier_not_text, "role"}} =
             stakeholder(zuri, case_triage, %{qualifiers: %{role: 3}})

    assert Render.error({:qualifiers_differ, ref}) =~ "set once"
  end

  @tag spec: "ontic.ontology.req.statement_qualifiers"
  test "a note alone never refuses a source, and the fact keeps the note it had",
       %{zuri: zuri, case_triage: case_triage} do
    sent = %{"note" => "Sent using Claude"}
    {:ok, %{fact: fact}} = stakeholder(zuri, case_triage, %{qualifiers: %{"role" => "reviewer"}})

    for {qualifiers, ts} <- [{sent, "4.1"}, {Map.put(sent, "role", "reviewer"), "4.2"}] do
      assert {:ok, %{fact: %{id: id}, outcome: :merged}} =
               stakeholder(zuri, case_triage, %{qualifiers: qualifiers, sources: [slack(ts)]})

      assert id == fact.id
    end

    assert Repo.reload!(fact).qualifiers == %{"role" => "reviewer"}
    assert Repo.aggregate(from(fs in FactSource, where: fs.fact_id == ^fact.id), :count) == 2
  end

  @tag spec: "ontic.ontology.req.statement_qualifiers"
  test "replace, a node merge and a combine carry qualifiers without a union", %{
    zuri: zuri,
    case_triage: case_triage,
    ticket: ticket
  } do
    {:ok, %{fact: blocked}} =
      Ontology.assert(:owner, %{
        subject_id: ticket.id,
        predicate: "status",
        value: "blocked",
        valid_from: ~U[2026-11-01 00:00:00Z],
        qualifiers: %{"scope" => "staging"}
      })

    {:ok, %{fact: done}} =
      Ontology.replace(
        :owner,
        blocked.id,
        %{value: "done", qualifiers: %{"scope" => "prod"}},
        [slack("2.1")]
      )

    assert done.qualifiers == %{"scope" => "prod"}
    assert Repo.reload!(blocked).qualifiers == %{"scope" => "staging"}

    # A merge moves the fact to the survivor with its qualifiers.
    {:ok, %{fact: _}} = stakeholder(zuri, case_triage, %{qualifiers: %{"role" => "owner"}})
    u = System.unique_integer([:positive])

    {:ok, zuri2} =
      Ontology.create_node(:owner, %{kind: :person, name: "Zuri Y #{u}", domain: :work})

    {:ok, _} = Ontology.merge_nodes(:owner, zuri2.id, zuri.id)

    assert [%Fact{qualifiers: %{"role" => "owner"}}] =
             Repo.all(
               from f in Fact,
                 where:
                   f.subject_id == ^zuri2.id and f.status == :current and is_nil(f.retired_at)
             )

    # Two values in conflict combine into one that keeps only what both said.
    {:ok, %{fact: _}} =
      Ontology.assert(:owner, %{
        subject_id: case_triage.id,
        predicate: "status",
        value: "green",
        qualifiers: %{"scope" => "prod", "via" => "standup"}
      })

    {:ok, %{conflict: conflict}} =
      Ontology.assert(:owner, %{
        subject_id: case_triage.id,
        predicate: "status",
        value: "amber",
        qualifiers: %{"scope" => "prod", "via" => "#triage"}
      })

    assert {:ok, %{fact: combined}} = Ontology.combine(:owner, conflict.id, "amber, recovering")
    assert combined.qualifiers == %{"scope" => "prod"}
  end
end
