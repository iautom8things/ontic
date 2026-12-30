defmodule Ontic.Ontology.MergingTest do
  use Ontic.DataCase, async: true

  alias Ontic.{Ontology, Projects}
  alias Ontic.Ontology.{Fact, Merging}

  @moduletag :ontology
  @moduletag spec: "ontic.ontology.req.merge_by_hand"

  defp project!(name) do
    slug = "merging-#{System.unique_integer([:positive])}"
    {:ok, project} = Projects.create(:owner, %{name: name, slug: slug, domain: :personal})
    project
  end

  defp thing!(name, attrs \\ %{}) do
    {:ok, node} =
      Ontology.create_node(
        :owner,
        Map.merge(%{kind: "project", name: name, domain: :personal}, attrs)
      )

    node
  end

  defp say!(subject, predicate, value, attrs \\ %{}) do
    object = if is_binary(value), do: %{value: value}, else: %{object_id: value.id}
    attrs = Map.merge(attrs, %{subject_id: subject, predicate: predicate})
    {:ok, %{fact: fact}} = Ontology.assert(:owner, Map.merge(attrs, object))
    fact
  end

  defp standing(id) do
    Repo.aggregate(
      from(f in Fact,
        where: f.subject_id == ^id or f.object_node_id == ^id,
        where: is_nil(f.retired_at) and f.status != :replaced
      ),
      :count
    )
  end

  test "the preview says what the merge then does" do
    project = project!("Harbor")
    loose = thing!("harbor-app")
    say!(project.node_id, "note", "Runs on two machines")
    say!(project.node_id, "status", "In use", %{valid_from: ~U[2026-11-01 09:00:00.000000Z]})
    say!(loose.id, "note", "Runs on two machines")
    say!(loose.id, "note", "Written in Elixir")
    say!(loose.id, "status", "Being built", %{valid_from: ~U[2026-10-01 09:00:00.000000Z]})

    assert Merging.preview(project.node_id, loose.id) ==
             %{moves: 3, doubles: 1, loops: 0, clashes: ["status"]}

    {:ok, _merge} = Ontology.merge_nodes(:owner, project.node_id, loose.id)
    # Two notes, and the newer status. The older one ended.
    assert standing(project.node_id) == 3
    assert standing(loose.id) == 0
    assert [%{name: "harbor-app", id: id}] = Merging.merged_into(project.node_id)

    {:ok, _change} = Ontology.unmerge(:owner, id)
    assert {standing(project.node_id), standing(loose.id)} == {2, 3}
    assert Merging.merged_into(project.node_id) == []
  end

  test "a link between the two ends, and one from a third thing to both becomes one" do
    [a, b, person] = [thing!("Pier"), thing!("pier-app"), thing!("Mo", %{kind: "person"})]
    kind = link_kind!()
    say!(a.id, kind, b)
    say!(person.id, kind, a)
    say!(person.id, kind, b)

    assert Merging.preview(a.id, b.id) == %{moves: 1, doubles: 1, loops: 1, clashes: []}
    {:ok, _merge} = Ontology.merge_nodes(:owner, a.id, b.id)
    assert standing(a.id) == 1
  end

  defp link_kind! do
    key = "touches_#{System.unique_integer([:positive])}"

    {:ok, _kind} =
      Ontology.propose_link_kind(:owner, %{
        key: key,
        label: "touches",
        object: :node,
        cardinality: :many,
        from_kinds: [],
        to_kinds: []
      })

    {:ok, _kind} = Ontology.approve_link_kind(:owner, key)
    key
  end

  test "a project's own thing stays, whichever is older, and else the older one" do
    loose = thing!("quay-app")
    project = project!("Quay")
    own = Merging.own([loose.id, project.node_id])
    assert Merging.order(loose.id, project.node_id, own) == {project.node_id, loose.id}
    assert Merging.order(project.node_id, loose.id, own) == {project.node_id, loose.id}

    younger = thing!("quay-two")
    assert Merging.order(younger.id, loose.id, MapSet.new()) == {loose.id, younger.id}
  end

  test "it finds things of the same kind and domain, and never a second project" do
    project = project!("Lantern Works")
    _other = project!("Lantern Works Two")
    loose = thing!("lantern-works")
    thing!("Lantern Works", %{kind: "person"})
    thing!("lantern-works", %{domain: :work})
    say!(loose.id, "note", "Has a lamp")

    assert [%{id: id, own?: false, project: nil, facts: 1}] =
             Merging.candidates(project.node_id, "LANTERN")

    assert id == loose.id
    assert [%{id: ^id}] = Merging.candidates(project.node_id, "")
    assert Merging.candidates(project.node_id, "100%") == []

    other = thing!("Beacon", %{aliases: ["Old Lantern"]})
    assert [%{id: found}] = Merging.candidates(project.node_id, "old lan")
    assert found == other.id
    # From a loose one both projects can be the same, and the one with the other name.
    assert length(Merging.candidates(loose.id, "lantern")) == 3
  end
end
