defmodule Ontic.Ontology.BatchConfirmationTest do
  use Ontic.DataCase, async: true

  @moduletag :ontology

  alias Ontic.{Ledger, Ontology, Pending, Projects}
  alias Ontic.Ontology.{Fact, FactSource}

  setup do
    Ontology.Seeds.run!()
    %{project: Projects.get_by_slug("triage", as: :owner)}
  end

  @tag spec: "ontic.ontology.req.confirmed_fact_change_needs_evidence"
  test "confirm_all changes live facts and closes their receipts in one undoable change", %{
    project: project
  } do
    first = fact!(project, "First batch finding")
    second = fact!(project, "Second batch finding")
    first_item = changed_item!(first)
    second_item = changed_item!(second)
    ids = [second.id, first.id, first.id]

    changes = Repo.aggregate(Ledger.Change, :count)
    assert {:error, :unknown_fact} = Ontology.confirm_all(:owner, ids ++ [Ecto.UUID.generate()])
    assert Repo.aggregate(Ledger.Change, :count) == changes
    assert Repo.get!(Fact, first.id).review == :unreviewed
    assert Pending.get(first_item.id).status == :open

    assert {:ok, %{change_id: change, facts: facts}} = Ontology.confirm_all(:owner, ids)
    assert Enum.map(facts, &{&1.id, &1.review}) == Enum.map(ids, &{&1, :confirmed})

    assert_audited(change, [first, second], [first_item, second_item])
    assert_receipt(first_item, first, change)
    assert_receipt(second_item, second, change)

    assert {:ok, _} = Ontology.undo(:owner, change)
    assert Repo.get!(Fact, first.id).review == :unreviewed
    assert Repo.get!(Fact, second.id).review == :unreviewed
    assert %{status: :open, receipt: nil} = Pending.get(first_item.id)
    assert %{status: :open, receipt: nil} = Pending.get(second_item.id)
  end

  @tag spec: "ontic.web.project.req.confirm"
  test "confirm_unreviewed only writes shown rows still in the project and source bucket", %{
    project: project
  } do
    source = %{kind: :manual, locator: %{name: "Batch confirmation source"}}
    eligible = fact!(project, "Keep in the bucket", source)
    item = changed_item!(eligible)
    reviewed = fact!(project, "Reviewed before this tap", source)
    changed = fact!(project, "Changed before this tap", source)
    conflict = fact!(project, "Conflicted before this tap", source)

    wrong_source =
      fact!(project, "Unreviewed with another source", %{source | locator: %{name: "Other"}})

    {:ok, other} = Projects.create(:owner, %{name: "Other project", domain: :work})
    outside = fact!(other, "Cites the source from another project", source)
    not_shown = fact!(project, "Arrived after the list rendered", source)

    shown = [reviewed.id, changed.id, conflict.id, wrong_source.id, outside.id, eligible.id]
    source_id = Repo.get_by!(FactSource, fact_id: eligible.id).source_id
    assert {:ok, _} = Ontology.confirm(:owner, reviewed.id)

    assert {:ok, _} =
             Ledger.transact({:system, :fixture}, "Changed the review bucket", fn _ ->
               Repo.update!(Ecto.Changeset.change(changed, agent_changed: true))
               Repo.update!(Ecto.Changeset.change(conflict, status: :conflict))
               {:ok, :changed}
             end)

    assert {:ok, %{change_id: change, facts: [%{id: id, ref: ref}]}} =
             Ontology.confirm_unreviewed(:owner, shown, project, source_id)

    assert {id, ref} == {eligible.id, eligible.ref}
    assert_audited(change, [eligible], [item])
    assert_receipt(item, eligible, change)

    for fact <- [changed, conflict, wrong_source, outside, not_shown] do
      assert Repo.get!(Fact, fact.id).review == :unreviewed
    end

    changes = Repo.aggregate(Ledger.Change, :count)
    assert {:error, :no_facts} = Ontology.confirm_unreviewed(:owner, shown, project, source_id)
    assert Repo.aggregate(Ledger.Change, :count) == changes

    assert {:ok, _} = Ontology.undo(:owner, change)
    assert Repo.get!(Fact, eligible.id).review == :unreviewed
    assert %{status: :open, receipt: nil} = Pending.get(item.id)
    assert Repo.get!(Fact, reviewed.id).review == :confirmed
  end

  @tag skip: awaits(:search)
  @tag spec: "ontic.ontology.req.work_sessions_never_read_personal"
  @tag spec: "ontic.ontology.req.neighbors_capped_at_twelve"
  test "case-insensitive search obeys domain walls and neighbors past the SQL cap fold by kind",
       %{project: project} do
    visible = fact!(project, "MixedCASEIndex visible")
    {:ok, personal} = Projects.create(:owner, %{name: "Personal notes", domain: :personal})
    hidden = fact!(personal, "MixedCASEIndex private")

    assert %{facts: [%Fact{id: id}]} = Ontology.search("mixedcaseind", as: {:agent, :work})
    assert id == visible.id

    assert MapSet.new(Ontology.search("mixedcaseind", as: {:agent, :personal}).facts, & &1.id) ==
             MapSet.new([visible.id, hidden.id])

    peers =
      [{:person, "First person"}] ++
        Enum.map(1..17, &{:ticket, "Ticket #{&1}"}) ++
        [{:artifact, "Release notes"}, {:person, "Last person"}]

    refs =
      for {kind, name} <- peers do
        {:ok, peer} =
          Ontology.create_node(:owner, %{kind: kind, name: name, project_id: project.id})

        {:ok, %{fact: fact}} =
          Ontology.assert(:owner, %{
            subject_id: project.node_id,
            predicate: "relates_to",
            object_id: peer.id,
            project_id: project.id
          })

        if kind != :ticket, do: fact.ref
      end
      |> Enum.reject(&is_nil/1)

    assert [
             %{ref: first, node: %{name: "First person"}},
             %{ref: middle, node: %{name: "Release notes"}},
             %{ref: last, node: %{name: "Last person"}},
             %{fold: "ticket", count: 17}
           ] = Ontology.neighbors(project.node_id, as: :owner)

    assert [first, middle, last] == refs
  end

  defp fact!(project, value, source \\ nil) do
    assert {:ok, %{fact: fact}} =
             Ontology.assert({:system, :fixture}, %{
               subject_id: project.node_id,
               project_id: project.id,
               predicate: "note",
               value: value,
               sources: List.wrap(source)
             })

    assert fact.review == :unreviewed
    fact
  end

  defp changed_item!(fact) do
    assert {:ok, {_, item}} =
             Ledger.transact({:system, :fixture}, "Opened a change receipt", fn _ ->
               {:ok,
                Pending.open!(:owner, %{
                  kind: :agent_changed,
                  summary: "Changed finding",
                  refs: %{"fact_id" => fact.id},
                  project_id: fact.project_id
                })}
             end)

    item
  end

  defp assert_audited(change_id, facts, items) do
    assert %Ledger.Change{actor_kind: :owner} = Repo.get!(Ledger.Change, change_id)

    rows =
      Repo.all(
        from r in "change_rows",
          where: r.change_id == type(^change_id, Ecto.UUID),
          select: {r.table_name, type(r.row_id, Ecto.UUID), r.op}
      )

    assert Enum.sort(rows) ==
             Enum.sort(
               Enum.map(facts, &{"facts", &1.id, "UPDATE"}) ++
                 Enum.map(items, &{"pending_items", &1.id, "UPDATE"})
             )
  end

  defp assert_receipt(item, fact, change) do
    assert %{status: :settled, settled_change_id: ^change, receipt: receipt} =
             Pending.get(item.id)

    assert receipt == "Confirmed #{fact.ref}."
  end
end
