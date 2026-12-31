defmodule Ontic.Ontology.TypedLinksTest do
  # Typed values and links that never loop (ontic.ontology.req.typed_values,
  # ontic.ontology.req.links_never_loop).
  use Ontic.DataCase, async: true

  @moduletag :ontology

  import Ontic.ToolsHelpers, only: [clean_secrets: 1, seed!: 0]

  alias Ontic.{Ledger, Ontology, Pending}
  alias Ontic.Ontology.{Fact, LinkKind}

  setup :clean_secrets

  setup do
    %{triage: triage} = seed!()
    %{triage: triage}
  end

  defp link_kind!(attrs) do
    {:ok, {_change, link_kind}} =
      Ledger.transact({:system, :test}, "Added a typed link kind", fn _ ->
        {:ok,
         Repo.insert!(
           struct!(
             LinkKind,
             Map.merge(
               %{object: :value, cardinality: :many, status: :approved, label: attrs.key},
               attrs
             )
           )
         )}
      end)

    link_kind
  end

  defp ticket!(triage, name) do
    {:ok, node} =
      Ontology.create_node(:owner, %{kind: "ticket", name: name, project_id: triage.id})

    node
  end

  defp block!(a, b),
    do: Ontology.assert(:owner, %{subject_id: a.id, predicate: "blocked_by", object_id: b.id})

  defp value!(triage, predicate, value) do
    Ontology.assert(:owner, %{subject_id: triage.node_id, predicate: predicate, value: value})
  end

  defp changes, do: Repo.aggregate(Ledger.Change, :count)

  describe "typed values" do
    @tag spec: "ontic.ontology.req.typed_values"
    test "each type stores its canonical value and refuses a misfit with nothing written", %{
      triage: triage
    } do
      link_kind!(%{key: "due_on", value_type: :date})
      link_kind!(%{key: "last_seen", value_type: :datetime})
      link_kind!(%{key: "points", value_type: :number})
      link_kind!(%{key: "billable", value_type: :boolean})
      link_kind!(%{key: "tier", value_type: :enum, allowed_values: ["Gold", "Silver"]})

      for {predicate, given, stored} <- [
            {"due_on", " 2026-12-04 ", "2026-12-04"},
            {"last_seen", "2026-12-04T10:00:00+01:00", "2026-12-04T09:00:00Z"},
            {"points", "3", 3},
            {"points", 2.5, 2.5},
            {"billable", "TRUE", true},
            {"tier", "  gold ", "Gold"}
          ] do
        assert {:ok, %{fact: %Fact{value: ^stored}}} = value!(triage, predicate, given)
      end

      before = changes()

      assert {:error, {:value_type, "due_on", :date, "next Friday"}} =
               value!(triage, "due_on", "next Friday")

      assert {:error, {:value_type, "points", :number, "three"}} =
               value!(triage, "points", "three")

      assert {:error, {:value_type, "billable", :boolean, "maybe"}} =
               value!(triage, "billable", "maybe")

      assert {:error, {:value_not_allowed, "tier", "Bronze", ["Gold", "Silver"]}} =
               value!(triage, "tier", "Bronze")

      assert changes() == before
    end
  end

  describe "links that never loop" do
    @tag spec: "ontic.ontology.req.links_never_loop"
    test "a link to itself and a link that closes a loop write nothing", %{triage: triage} do
      [a, b, c] = for name <- ~w(CP-1 CP-2 CP-3), do: ticket!(triage, name)

      assert {:ok, _} = block!(a, b)
      assert {:ok, _} = block!(b, c)

      before = changes()
      assert {:error, :irreflexive} = block!(a, a)
      assert {:error, :cycle} = block!(c, a)
      assert changes() == before

      # A loop-free link of another kind is no business of blocked_by.
      assert {:ok, _} =
               Ontology.assert(:owner, %{
                 subject_id: c.id,
                 predicate: "relates_to",
                 object_id: a.id
               })
    end

    @tag spec: "ontic.ontology.req.links_never_loop"
    test "a link that stands again through Undo or Retract passes the same check", %{
      triage: triage
    } do
      [a, b, c] = for name <- ~w(CP-7 CP-8 CP-9), do: ticket!(triage, name)

      # b blocked_by a, then replaced by b blocked_by c; a then comes to
      # depend on b, so b blocked_by a may not stand again.
      {:ok, %{fact: b_to_a}} = block!(b, a)

      {:ok, %{fact: b_to_c}} =
        Ontology.replace(:owner, b_to_a.id, %{object_id: c.id}, [])

      {:ok, _} = block!(a, b)

      undo_id =
        Repo.one!(
          from r in "change_rows",
            where: r.table_name == "facts" and r.row_id == ^b_to_c.id and r.op == "INSERT",
            select: type(r.change_id, Ecto.UUID)
        )

      before = changes()
      assert {:error, :cycle} = Ontology.undo(:owner, undo_id)
      assert {:error, :cycle} = Ontology.retract(:owner, b_to_c.id)
      assert changes() == before
      assert Repo.get!(Fact, b_to_a.id).status == :replaced
    end

    @tag spec: "ontic.ontology.req.links_never_loop"
    test "a merge that closes a loop keeps the links and reports them", %{triage: triage} do
      [a, b, b_alias] = for name <- ~w(CP-10 CP-11 CP-11b), do: ticket!(triage, name)
      {:ok, %{fact: a_to_b}} = block!(a, b)
      {:ok, _} = block!(b_alias, a)

      assert {:ok, %{moved: moved}} = Ontology.merge_nodes(:owner, b.id, b_alias.id)
      [%{to: moved_id}] = moved
      moved = Repo.get!(Fact, moved_id)

      assert [item] =
               Pending.list_open(DateTime.utc_now(), kind: :report)
               |> Enum.filter(&(&1.refs["about"] == "loop"))

      assert Enum.sort(item.refs["fact_refs"]) == Enum.sort([a_to_b.ref, moved.ref])
      assert item.summary =~ "Merging CP-11b into CP-11 made a loop of blocked by links"
      assert Fact.standing?(moved)

      Pending.Over.settle(DateTime.utc_now())
      assert Pending.get(item.id).status == :open

      {:ok, _} = Ontology.retract(:owner, moved.id)
      Pending.Over.settle(DateTime.utc_now())
      assert Pending.get(item.id).status == :settled
    end
  end
end
