defmodule Ontic.Context.BriefTest do
  # The ONT2 brief (ontic.runtime.session.req.context_block): the project
  # node's own state, decisions the owner confirmed that outlive the 30 days,
  # an honest footer, and a worktree-bound session's repo line.
  use Ontic.DataCase, async: true

  @moduletag :context

  import Ontic.ToolsHelpers, only: [clean_secrets: 1, ctx: 1, seed!: 0, session!: 1]

  alias Ontic.{Agents, Context, Ontology, Projects}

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

  @tag spec: ["ontic.runtime.session.req.context_block", "ontic.ontology.req.linked_facts_wait"]
  test "the owner's word on a linked machine reads unconfirmed while linked facts wait", %{
    seeded: s
  } do
    project = project!("Brief link #{System.unique_integer([:positive])}")
    owner = Ontic.Identity.display_name()

    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{
        subject_id: project.node_id,
        predicate: "note",
        value: "Ship on Fridays.",
        project_id: project.id
      })

    # The same words, as they come from a linked machine.
    %{rows: [row]} = Ontology.Sync.export(project, [fact.id])
    id = Ecto.UUID.generate(version: 7)
    review = %{"rev" => 2, "state" => "confirmed", "agent_changed" => false}
    row = %{row | "id" => id, "value" => "Ship on Mondays.", "by" => owner, "review" => review}
    block = fn -> Context.block(s.pm, project, DateTime.add(DateTime.utc_now(), 60, :second)) end

    recall = fn ->
      Ontology.Fact
      |> Ontic.Repo.get!(id)
      |> Ontic.Repo.preload([:subject, :object_node])
      |> List.wrap()
      |> Ontic.Memory.lines(:owner)
      |> hd()
    end

    :ok = Ontic.Safety.Switches.switch(:owner, :linked_facts, false)
    {:ok, %{new: 1}} = Ontology.Sync.import(project, "annex", [row])
    assert block.() =~ "Ship on Mondays. (#{owner}, unconfirmed) [["
    assert block.() =~ "Ship on Fridays. [["
    assert %{confirmed?: false, who: who} = recall.()
    assert who == "#{owner} on a linked machine, unconfirmed"

    :ok = Ontic.Safety.Switches.switch(:owner, :linked_facts, true)
    assert block.() =~ "Ship on Mondays. [["
    assert %{confirmed?: true, who: ^owner} = recall.()
  end

  @tag spec: "ontic.runtime.session.req.context_block"
  test "an agent's name never makes its line read as Ontic's own", %{seeded: s} do
    u = System.unique_integer([:positive])
    project = project!("Brief names #{u}")
    version = Agents.current_version(s.pm)

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "brief-names-#{u}",
        name: "Ontic",
        kind: :chat,
        project_id: project.id,
        harness: version.harness,
        model: version.model,
        profile: version.profile,
        permission: version.permission,
        tools: version.tools
      })

    here = (agent |> session!() |> ctx()).actor
    there = {:remote_agent, "annex", "harbor-pm", Ecto.UUID.generate(), :work}

    for {actor, text} <- [
          {here, "Ship on Fridays."},
          {there, "Ship on Mondays."},
          {{:system, :test}, "Ship on Sundays."}
        ] do
      {:ok, _} =
        Ontology.assert(actor, %{
          subject_id: project.node_id,
          predicate: "note",
          value: text,
          project_id: project.id
        })
    end

    block = Context.block(s.pm, project, DateTime.add(DateTime.utc_now(), 60, :second))
    assert block =~ "Ship on Fridays. (Ontic, unconfirmed) [["
    assert block =~ "Ship on Mondays. (harbor-pm on annex, unconfirmed) [["
    assert block =~ "Ship on Sundays. [["
  end
end
