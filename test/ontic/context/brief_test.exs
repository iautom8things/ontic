defmodule Ontic.Context.BriefTest do
  # The ONT2 brief (ontic.runtime.session.req.context_block): the project
  # node's own state, decisions the owner confirmed that outlive the 30 days,
  # an honest footer, and a worktree-bound session's repo line.
  use Ontic.DataCase, async: true

  @moduletag :context

  import Ontic.ToolsHelpers, only: [clean_secrets: 1, ctx: 1, seed!: 0, session!: 1]

  alias Ontic.{Context, Ontology, Projects}

  setup :clean_secrets

  setup do
    seeded = seed!()
    %{seeded: seeded, now: DateTime.utc_now()}
  end

  defp days_ago(now, days), do: DateTime.add(now, -days * 86_400, :second)

  defp fact!(attrs) do
    {:ok, %{fact: fact}} = Ontology.assert(:owner, attrs)
    fact
  end

  defp decision!(project, name, at) do
    {:ok, node} =
      Ontology.create_node(:owner, %{kind: :decision, name: name, project_id: project.id})

    fact!(%{
      subject_id: node.id,
      predicate: "status",
      value: "decided",
      project_id: project.id,
      valid_from: at
    })
  end

  defp project!(name) do
    {:ok, project} = Projects.create(:owner, %{name: name, domain: :work})
    project
  end

  @tag spec: "ontic.runtime.session.req.context_block"
  test "project state, recent and confirmed old decisions, and the citation line", %{
    seeded: s,
    now: now
  } do
    project = project!("Brief state #{System.unique_integer([:positive])}")

    state =
      fact!(%{
        subject_id: project.node_id,
        predicate: "status",
        value: "on track",
        project_id: project.id
      })

    recent = decision!(project, "Ship the poller", days_ago(now, 3))
    kept = decision!(project, "Use Postgres", days_ago(now, 90))
    dropped = decision!(project, "Try Redis", days_ago(now, 60))
    {:ok, _} = Ontology.confirm(:owner, kept.id)

    block = Context.block(s.pm, project, DateTime.add(DateTime.utc_now(), 60, :second))

    assert block =~ "## Project state\n- #{project.name}: status on track [[#{state.ref}]]"

    assert block =~
             "## Decisions, last 30 days and older ones Owner confirmed\n" <>
               "- Ship the poller: status decided [[#{recent.ref}]]\n" <>
               "- Use Postgres: status decided [[#{kept.ref}]]"

    refute block =~ dropped.ref

    assert block =~
             "\nFacts listed above are ready to cite as [[f-...]]; use ontology_get only to drill into an unlisted id or full history."

    refute block =~ "left out to fit"
  end

  @tag spec: "ontic.runtime.session.req.context_block"
  test "a line names who wrote it and reads unconfirmed until the owner confirms it", %{seeded: s} do
    project = project!("Brief authors #{System.unique_integer([:positive])}")
    agent = (s.pm |> session!() |> ctx()).actor

    {:ok, %{fact: rule}} =
      Ontic.Memory.remember(agent, %{text: "Ship on Fridays.", type: "rule", project: project})

    {:ok, %{fact: collected}} =
      Ontology.assert({:backfill, "run"}, %{
        subject_id: project.node_id,
        predicate: "note",
        value: "The queue is long.",
        project_id: project.id
      })

    block = fn -> Context.block(s.pm, project, DateTime.add(DateTime.utc_now(), 60, :second)) end

    assert block.() =~ "note Ship on Fridays. (#{s.pm.name}, unconfirmed) [[#{rule.ref}]]"

    assert block.() =~
             "note The queue is long. (collected by Ontic, unconfirmed) [[#{collected.ref}]]"

    {:ok, _} = Ontology.confirm(:owner, rule.id)
    assert block.() =~ "note Ship on Fridays. [[#{rule.ref}]]"
  end
end
