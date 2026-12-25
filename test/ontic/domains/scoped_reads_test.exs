defmodule Ontic.Domains.ScopedReadsTest do
  # The domain rule on reads, at the Ontology and project read layer: a
  # session on a work profile gets no personal node, no fact touching one and
  # no personal project; a personal session reads both. B2 repeats it over
  # /mcp and the status tools.
  use Ontic.DataCase, async: true

  @moduletag :domains

  alias Ontic.{Ontology, Projects}
  alias Ontic.Ontology.Node

  setup do
    Ontology.Seeds.run!()
    triage = Projects.get_by_slug("triage")
    {:ok, env} = Projects.create(:owner, %{name: "Agent environment", domain: :personal})
    work = Repo.get!(Node, triage.node_id)
    personal = Repo.get!(Node, env.node_id)

    for {node, project, value} <- [
          {personal, env, "CANARY-PERSONAL"},
          {work, triage, "CANARY-WORK"}
        ] do
      {:ok, _} =
        Ontology.assert(:owner, %{
          subject_id: node.id,
          predicate: "note",
          value: value,
          project_id: project.id
        })
    end

    {:ok, %{fact: link}} =
      Ontology.assert(:owner, %{
        subject_id: work.id,
        predicate: "relates_to",
        object_id: personal.id
      })

    %{work: work, personal: personal, link: link, env: env}
  end

  defp reads(ctx, scope) do
    [
      Ontology.search("CANARY", as: scope),
      Ontology.neighbors(ctx.work.id, as: scope),
      Ontology.facts_for(ctx.work.id, as: scope),
      Ontology.facts_for(ctx.personal.id, as: scope),
      Ontology.explain(ctx.link.ref, as: scope),
      Ontology.get(ctx.personal.id, as: scope),
      Projects.list(as: scope),
      Projects.get(ctx.env.id, as: scope)
    ]
  end

  @tag skip: awaits(:search)
  @tag spec: "ontic.domains.req.scoped_reads"
  @tag spec: "ontic.ontology.req.work_sessions_never_read_personal"
  test "work sessions read nothing personal (including moved projects), while personal sessions read both",
       ctx do
    seen = inspect(reads(ctx, {:agent, :work}), limit: :infinity)
    refute seen =~ "CANARY-PERSONAL"
    refute seen =~ "Agent environment"
    refute seen =~ ctx.link.ref

    assert ["CANARY-WORK"] =
             Enum.map(Ontology.search("CANARY", as: {:agent, :work}).facts, & &1.value)

    assert Enum.map(Projects.list(as: {:agent, :work}), & &1.slug) == ["triage"]

    values = Enum.map(Ontology.search("CANARY", as: {:agent, :personal}).facts, & &1.value)
    assert Enum.sort(values) == ["CANARY-PERSONAL", "CANARY-WORK"]
    assert {:ok, _} = Ontology.explain(ctx.link.ref, as: {:agent, :personal})

    {:ok, routing} = Projects.create(:owner, %{name: "Case routing", domain: :work})

    {:ok, decision} =
      Ontology.create_node(:owner, %{
        kind: :decision,
        name: "CANARY-ROUTING-NODE",
        project_id: routing.id
      })

    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{
        subject_id: decision.id,
        predicate: "note",
        value: "CANARY-ROUTING-FACT"
      })

    assert {:ok, %{domain: :personal}} =
             Projects.update(:owner, routing, %{domain: :personal})

    assert %{nodes: [], facts: []} = Ontology.search("CANARY-ROUTING", as: {:agent, :work})
    assert {:error, :not_found} = Ontology.get(fact.ref, as: {:agent, :work})
    assert %{nodes: [_], facts: [_]} = Ontology.search("CANARY-ROUTING", as: {:agent, :personal})

    assert {:error, {:domain_rule, _}} =
             Ontology.create_node(:owner, %{
               kind: :decision,
               name: "Work node in a personal project",
               domain: :work,
               project_id: routing.id
             })
  end
end
