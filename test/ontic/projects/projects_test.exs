defmodule Ontic.Projects.ProjectsTest do
  # Projects and their nodes, an agent's project starting personal with a
  # report, and project_id on every project-scoped row and its history.
  use Ontic.DataCase, async: true

  @moduletag :projects

  alias Ontic.{Agents, Domains, Ontology, Pending, Projects}
  alias Ontic.Holds.Hold
  alias Ontic.Ontology.{Fact, FactSource, Node, Source}
  alias Ontic.Pending.Item
  alias Ontic.Sessions.Session

  setup do
    Ontology.Seeds.run!()
    :ok
  end

  defp session!(slug) do
    agent = Agents.get(slug)
    version = Agents.current_version(agent)

    session =
      Repo.insert!(%Session{
        agent_id: agent.id,
        agent_version_id: version.id,
        kind: :chat,
        harness: version.harness,
        model: version.model,
        profile: version.profile,
        domain: Domains.domain_of({version.harness, version.profile}),
        project_id: agent.project_id,
        status: :running
      })

    {{:agent, agent.id, session.id, 4}, session}
  end

  # The project_id each change_rows entry for a row recorded.
  defp recorded(table, id) do
    Repo.query!(
      "SELECT DISTINCT project_id FROM change_rows WHERE table_name = $1 AND row_id = $2",
      [table, id]
    ).rows
    |> Enum.map(fn [project] -> project && Ecto.UUID.load!(project) end)
  end

  @tag spec: "ontic.domains.req.scoped_reads"
  test "Sources cannot redirect an invisible project id to a visible slug" do
    {:ok, hidden} = Projects.create(:owner, %{name: "Hidden", domain: :personal})
    {:ok, visible} = Projects.create(:owner, %{name: "Visible", slug: hidden.id, domain: :work})
    {_actor, session} = session!("triage-pm")
    ctx = Ontic.ToolsHelpers.ctx(session)
    assert ctx.scope == {:agent, :work}
    assert Projects.get_by_slug(hidden.id, as: ctx.scope).id == visible.id

    assert {:error, message} =
             Ontic.Tools.Sources.call("sources.refresh", %{"project" => hidden.id}, ctx)

    assert message == "No project #{hidden.id} is visible to this session."
  end

  @tag spec: "ontic.ontology.req.projects_have_nodes"
  @tag spec: "ontic.domains.req.agent_projects_personal"
  test "a project an agent creates keeps its domain (or defaults to caller domain), has its node and opens one report" do
    {chief, _session} = session!("chief-of-staff")

    assert {:ok, routing} = Projects.create(chief, %{name: "Case routing proj"})
    assert routing.domain == :personal
    assert routing.slug == "case-routing-proj"
    assert Ontic.Projects.Project.slugify(" Case routing! ") == "case-routing"

    assert %Node{kind_key: "project", name: "Case routing proj", domain: :personal} =
             node = Repo.get!(Node, routing.node_id)

    assert node.project_id == routing.id

    assert [report] = Pending.list_open(DateTime.utc_now(), kind: :report)
    assert report.summary =~ "Case routing proj"
    assert report.refs == %{"project_id" => routing.id}

    for project <- Projects.list(as: :owner),
        do: assert(%Node{kind_key: "project"} = Repo.get!(Node, project.node_id))
  end

  @tag spec: "ontic.ontology.req.projects_have_nodes"
  test "The owner adopts a project node filed under Triage and keeps its facts" do
    triage = Projects.get_by_slug("triage", as: :owner)

    assert {:ok, node} =
             Ontology.create_node(:owner, %{
               kind: "project",
               name: "cedar-proj",
               domain: :personal,
               project_id: triage.id
             })

    assert {:ok, %{fact: fact}} =
             Ontology.assert(:owner, %{
               subject_id: node.id,
               predicate: "note",
               value: "Cedar has a release checklist",
               project_id: triage.id
             })

    assert {:ok, cedar} = Projects.create(:owner, %{name: "Cedar-proj", domain: :work})
    assert cedar.node_id == node.id

    assert %{name: "Cedar-proj", domain: :work, project_id: project_id} = Repo.reload!(node)
    assert project_id == cedar.id

    assert %{subject_id: subject_id, project_id: fact_project_id, ref: ref} = Repo.reload!(fact)
    assert subject_id == node.id
    assert fact_project_id == triage.id
    assert ref == fact.ref
  end

  @tag spec: "ontic.platform.project_id_on_rows"
  test "facts, sources, pending items, holds and session records carry the project, and so does their history" do
    triage = Projects.get_by_slug("triage")
    {pm, session} = session!("triage-pm")
    node = Repo.get!(Node, triage.node_id)

    {:ok, _} =
      Ontology.propose_link_kind(:owner, %{
        key: "poll_interval_proj",
        label: "poll interval",
        object: :value,
        cardinality: :one
      })

    source = %{kind: :slack_message, locator: %{channel: "C07TRIAGE", ts: "1732712345.000100"}}

    at = %{
      subject_id: node.id,
      predicate: "poll_interval_proj",
      project_id: triage.id,
      sources: [source]
    }

    {:ok, %{fact: a}} = Ontology.assert(pm, Map.put(at, :value, "30 seconds"))
    {:ok, %{fact: b, conflict: conflict}} = Ontology.assert(pm, Map.put(at, :value, "60 seconds"))
    {:ok, other} = Projects.create(:owner, %{name: "Triage spinoff", domain: :personal})

    {:ok, _} =
      Ontic.Holds.open_tool(
        %{agent_id: session.agent_id, session_id: session.id, project_id: other.id},
        %Ontic.Runtime.Gate.Call{tool: "Bash", command: "rm -rf /tmp/example", cwd: "/tmp"},
        :delete,
        "digest-proj"
      )

    assert session.project_id == triage.id
    assert Enum.all?([a, b, conflict], &(&1.project_id == triage.id))
    assert [%Source{project_id: project_id} | _] = Repo.all(Source)
    assert project_id == triage.id
    assert Repo.all(from fs in FactSource, select: fs.project_id) |> Enum.uniq() == [triage.id]

    assert [%Item{project_id: ^project_id}] =
             Pending.list_open(DateTime.utc_now(), kind: :conflict)

    assert [%Hold{project_id: hold_project}] = Repo.all(Hold)
    assert hold_project == other.id

    [hold] = Repo.all(Hold)
    [hold_item] = Pending.list_open(DateTime.utc_now(), kind: :hold)
    [conflict_item] = Pending.list_open(DateTime.utc_now(), kind: :conflict)
    fact_sources = Repo.all(from fs in FactSource, select: fs.id)

    rows =
      [
        {"facts", a.id},
        {"facts", b.id},
        {"sources", hd(Repo.all(Source)).id},
        {"conflicts", conflict.id}
      ] ++
        [{"pending_items", conflict_item.id}, {"projects", triage.id}] ++
        for(id <- fact_sources, do: {"fact_sources", id})

    for {table, id} <- rows do
      assert recorded(table, id) == [triage.id], "#{table} #{id} history lacks triage"
    end

    for {table, id} <- [
          {"holds", hold.id},
          {"pending_items", hold_item.id},
          {"projects", other.id}
        ],
        do: assert(recorded(table, id) == [other.id])

    assert Repo.aggregate(from(f in Fact, where: f.project_id != ^triage.id), :count) == 0
  end

  describe "B1 review follow-ups" do
    @tag spec: "ontic.domains.req.other_fields_act"
    test "an agent's rename opens an agent_changed item with the old values, and Restore puts them back" do
      {:ok, proj} = Projects.create(:owner, %{name: "Case ops proj", domain: :work})
      {actor, _session} = session!("chief-of-staff")

      assert {:ok, %{name: "Triage ops", workdir: "/tmp/triage"}} =
               Projects.update(actor, proj, %{
                 "name" => "Triage ops",
                 "workdir" => "/tmp/triage"
               })

      assert [item] = Pending.open_for(:agent_changed, "project_id", proj.id)
      assert item.refs["fields"] == ["name", "workdir"]
      assert item.refs["from"] == %{"name" => "Case ops proj", "workdir" => nil}
      assert item.refs["to"] == %{"name" => "Triage ops", "workdir" => "/tmp/triage"}
      assert item.summary =~ "Chief of staff changed Case ops proj's name and workdir."

      assert {:ok, restored} = Pending.restore(:owner, item.id)
      assert %{name: "Case ops proj", workdir: nil, domain: :work} = restored
      assert Repo.get!(Node, proj.node_id).name == "Case ops proj"
      assert Pending.get(item.id).status == :settled
    end
  end
end
