defmodule Ontic.Ontology.ResolverTest do
  # Which claims stand for a decision in Current decisions and in the block
  # an agent reads.
  use Ontic.DataCase, async: true

  @moduletag :ontology

  import Ontic.ToolsHelpers, only: [clean_secrets: 1, seed!: 0, session!: 2]

  alias Ontic.{Context, Ontology, Projects}
  alias Ontic.Context.Since
  alias Ontic.Ontology.Resolver

  setup :clean_secrets

  setup do
    {:ok, project} = Projects.create(:owner, %{name: "Queue plans", domain: :work})
    %{project: project}
  end

  defp node!(project, kind, name) do
    {:ok, node} = Ontology.create_node(:owner, %{kind: kind, name: name, project_id: project.id})
    node
  end

  defp fact!(subject, predicate, attrs, actor \\ :owner) do
    {:ok, %{fact: fact}} =
      Ontology.assert(
        actor,
        Map.merge(attrs, %{
          subject_id: subject.id,
          predicate: predicate,
          project_id: subject.project_id
        })
      )

    fact
  end

  defp rows(project, group \\ :current),
    do: for(f <- Resolver.agreements(project)[group], do: {f.subject.name, f.predicate})

  defp lines(project) do
    {lines, _pins} = Context.claims(project, :work, DateTime.utc_now())
    Enum.join(lines, "\n")
  end

  @tag spec: ["ontic.web.project.req.fact_panel", "ontic.ontology.req.decision_records"]
  test "a decided status keeps its row when who decided and why are recorded", %{project: p} do
    queue = node!(p, :decision, "Queue")
    premise = fact!(node!(p, :repo, "Job runner"), "note", %{value: "One database"})
    fact!(queue, "status", %{value: "decided"})
    fact!(queue, "decided_by", %{object_id: node!(p, :person, "Ana Diaz").id})
    fact!(queue, "because", %{value: "It is cheap", derived_from: [premise.ref]})

    assert rows(p) == [{"Queue", "status"}]
    assert lines(p) =~ "Queue: status decided"
    assert lines(p) =~ "Queue: because It is cheap"

    {:ok, _} = Ontology.retract(:owner, premise.id)
    assert rows(p) == [{"Queue", "status"}]
    assert rows(p, :attention) == [{"Queue", "because"}]
  end

  @tag spec: ["ontic.ontology.req.project_truth", "ontic.runtime.session.req.context_block"]
  test "a quiet inference hides its reason until the decision has another claim" do
    %{triage: p, pm: pm} = seed!()
    agent = {:agent, pm.id, session!(pm, turn: 1).id, 1}
    before = DateTime.utc_now()

    since = fn ->
      list = Since.build(pm, DateTime.utc_now(), :work, nil, from: before)
      for kind <- list.kinds, line <- kind.newest, do: line.text
    end

    {:ok, %{fact: %{review: :unreviewed} = inference}} =
      Ontology.capture_agreement(agent, p, "Queue", "Use Redis", %{"role" => "provisional"})

    queue = Repo.get!(Ontology.Node, inference.subject_id)
    fact!(queue, "because", %{value: "It is cheap"}, agent)
    fact!(queue, "supersedes", %{object_id: node!(p, :decision, "Old queue").id}, agent)

    assert rows(p) == []
    refute lines(p) =~ "It is cheap"
    refute lines(p) =~ "Old queue"
    refute Enum.any?(since.(), &(&1 =~ "It is cheap"))

    fact!(queue, "note", %{value: "Trial ends Monday"})
    assert rows(p) == [{"Queue", "note"}]
    assert lines(p) =~ "It is cheap"
    assert Enum.any?(since.(), &(&1 =~ "It is cheap"))
  end

  @tag spec: "ontic.runtime.session.req.since_list"
  test "the since list judges a quiet inference by facts from before the visit too" do
    %{triage: p, pm: pm} = seed!()
    agent = {:agent, pm.id, session!(pm, turn: 1).id, 1}
    infer = &Ontology.capture_agreement(agent, p, &1, "Use Redis", %{"role" => "provisional"})

    {:ok, %{fact: inference}} = infer.("Queue")
    claimed = node!(p, :decision, "Cache")
    fact!(claimed, "note", %{value: "Trial ends Monday"})
    visit = DateTime.utc_now()

    fact!(
      Repo.get!(Ontology.Node, inference.subject_id),
      "because",
      %{value: "It is cheap"},
      agent
    )

    {:ok, %{fact: %{subject_id: subject_id}}} = infer.("Cache")
    assert subject_id == claimed.id
    fact!(claimed, "because", %{value: "It is fast"}, agent)

    list = Since.build(pm, DateTime.utc_now(), :work, nil, from: visit)
    text = for kind <- list.kinds, line <- kind.newest, do: line.text
    assert [line] = Enum.filter(text, &(&1 =~ "because"))
    assert line =~ "Cache: because It is fast"
  end

  @tag spec: "ontic.ontology.req.decision_records"
  test "an old unreviewed replacement still marks the decision it replaced", %{project: p} do
    old = node!(p, :decision, "Old queue")
    new = node!(p, :decision, "New queue")
    ago = DateTime.add(DateTime.utc_now(), -200, :day)
    {:ok, _} = Ontology.confirm(:owner, fact!(old, "note", %{value: "Use Redis"}).id)
    fact!(new, "note", %{value: "Use Postgres", valid_from: ago})
    fact!(new, "supersedes", %{object_id: old.id, valid_from: ago})

    assert lines(p) =~ "(superseded by New queue)"
    refute lines(p) =~ "Use Postgres"
  end

  @tag spec: "ontic.ontology.req.decision_records"
  test "a replaced decision names its replacement and keeps its state", %{project: p} do
    old = node!(p, :decision, "Old queue")
    new = node!(p, :decision, "New queue")
    held = fact!(old, "note", %{value: "Use Redis"})
    choice = fact!(new, "note", %{value: "Use Postgres"})
    refute lines(p) =~ "superseded by"

    fact!(new, "supersedes", %{object_id: old.id})

    assert %{"Old queue" => ["New queue"], "New queue" => []} =
             Map.new(Resolver.agreements(p).current, &{&1.subject.name, &1.superseded_by})

    assert lines(p) =~ "Old queue: note Use Redis [[#{held.ref}]] (superseded by New queue)"
    assert %{status: :current, retired_at: nil} = Repo.reload!(held)

    {:ok, _} = Ontology.retract(:owner, choice.id)
    refute lines(p) =~ "superseded by"
  end
end
