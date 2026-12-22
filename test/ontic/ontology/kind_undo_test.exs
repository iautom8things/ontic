defmodule Ontic.Ontology.KindUndoTest do
  # Undo on approving a kind or link kind proposal
  # (ontic.ontology.req.kind_approval_undo): the approval goes back to
  # proposed and its proposal item opens again, until something uses it.
  use Ontic.DataCase, async: true

  @moduletag :ontology

  import Ontic.ToolsHelpers, only: [clean_secrets: 1, seed!: 0, session!: 2]

  alias Ontic.{Attention, Ontology, Pending}
  alias Ontic.Ontology.{Kind, LinkKind}

  setup :clean_secrets

  setup do
    seeded = seed!()
    session = session!(seeded.pm, %{turn: 2})
    %{pm: {:agent, seeded.pm.id, session.id, 2}}
  end

  defp proposal(ref_key, key), do: hd(Pending.open_for(:proposal, ref_key, key))

  @tag spec: "ontic.ontology.req.kind_approval_undo"
  @tag spec: "ontic.ontology.scn.undo_kind_approval"
  @tag spec: "ontic.ontology.req.agents_propose_owner_approves"
  test "Undo on approving an unused kind and link kind puts both back to proposed and reopens them",
       %{pm: pm} do
    {:ok, _} =
      Ontology.propose_kind(pm, %{
        key: "vendor",
        label: "Vendor",
        family: :people,
        glyph: "circle"
      })

    {:ok, _} =
      Ontology.propose_link_kind(pm, %{
        key: "supplied_by",
        label: "supplied by",
        object: :node,
        cardinality: :many
      })

    for {ref_key, key, schema} <- [
          {"kind_key", "vendor", Kind},
          {"link_kind_key", "supplied_by", LinkKind}
        ] do
      item = proposal(ref_key, key)

      assert {:ok, %{approved: %{status: :approved}, change_id: change}} =
               Attention.approve_proposal(item.id)

      assert change == Pending.get(item.id).settled_change_id

      assert {:ok, _} = Ontology.undo(:owner, change)
      assert %{status: :proposed} = Repo.get_by!(schema, key: key)
      assert %{status: :open, settled_change_id: nil} = Pending.get(item.id)
      assert {:error, :changed_since} = Ontology.undo(:owner, change)
    end

    assert {:error, {:proposed_kind, "vendor"}} =
             Ontology.create_node(:owner, %{kind: "vendor", name: "Acme", domain: :work})
  end

  @tag spec: "ontic.ontology.req.kind_approval_undo"
  test "a kind a node already uses keeps its approval", %{pm: pm} do
    {:ok, _} =
      Ontology.propose_kind(pm, %{
        key: "vendor",
        label: "Vendor",
        family: :people,
        glyph: "circle"
      })

    item = proposal("kind_key", "vendor")
    {:ok, _} = Ontology.approve_kind(:owner, "vendor")
    change = Pending.get(item.id).settled_change_id
    {:ok, _} = Ontology.create_node(:owner, %{kind: "vendor", name: "Acme", domain: :work})

    assert {:error, :changed_since} = Ontology.undo(:owner, change)
    assert %{status: :approved} = Repo.get_by!(Kind, key: "vendor")
    assert %{status: :settled} = Pending.get(item.id)
  end
end
