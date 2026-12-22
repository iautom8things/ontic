defmodule Ontic.Repos.EnsureProjectTest do
  # Repos.ensure_project/3 tracks a catalog repo as a project in one change,
  # links the repo's node in its own domain without reparenting it, and
  # never crosses domains on a bare folder name.
  use Ontic.DataCase, async: true

  @moduletag :repos

  import Ecto.Query, only: [from: 2]
  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 1]

  alias Ontic.{Files, Ontology, Projects, Repo, Repos}
  alias Ontic.Ledger.Change
  alias Ontic.Ontology.{Fact, Node}
  alias Ontic.Projects.Project
  alias Ontic.Repos.Catalog

  setup do
    on_exit(&Catalog.reset!/0)
    Catalog.reset!()
    seed!()
  end

  defp entry!(repo_key, path, domain) do
    entry = %{
      repo_key: repo_key,
      remote_owner: repo_key |> String.split("/") |> hd(),
      basename: Path.basename(path),
      display_name: Path.basename(path),
      path: path,
      alternate_paths: [],
      domain: domain,
      domain_source: :domain_rule,
      bw_listed?: false,
      last_activity_at: DateTime.utc_now()
    }

    :ok = Catalog.put_for_test(entry)
    entry
  end

  defp repo_node!(attrs) do
    {:ok, node} = Ontology.create_node(:owner, Map.put(attrs, :kind, "repo"))
    node
  end

  defp changes(reason),
    do: Repo.aggregate(from(c in Change, where: c.reason == ^reason), :count)

  defp belongs_to_facts,
    do: Repo.aggregate(from(f in Fact, where: f.predicate == "belongs_to"), :count)

  @tag spec: "ontic.ontology.req.repo_node_reconciled"
  test "makes one unpinned unit project and its repo node once, with no fact" do
    entry!("northwind/cedar", "/Users/example/dev/work/cedar", :work)
    facts = belongs_to_facts()

    assert {:ok, project} = Repos.ensure_project(:owner, "northwind/cedar")
    assert {:ok, ^project} = Repos.ensure_project(:owner, "northwind/cedar")

    assert %Project{
             name: "cedar",
             slug: "cedar",
             kind: :unit,
             domain: :work,
             rail_pinned: false,
             repo_key: "northwind/cedar",
             workdir: "/Users/example/dev/work/cedar"
           } = project

    assert changes("Tracked the repo northwind/cedar as a project") == 1

    assert %Node{
             kind_key: "repo",
             name: "cedar",
             domain: :work,
             props: %{"repo_key" => "northwind/cedar", "path" => "/Users/example/dev/work/cedar"}
           } = node = Repo.get!(Node, project.repo_node_id)

    assert node.project_id == project.id
    assert "northwind/cedar" in node.aliases
    assert Projects.node_ids(project) == [project.node_id, node.id]
    assert belongs_to_facts() == facts
  end

  @tag spec: "ontic.ontology.req.repo_node_reconciled"
  test "never takes Support triage's work repo node into the personal specled_ex project",
       %{triage: triage} do
    triage_node = repo_node!(%{name: "specled_ex", project_id: triage.id})
    assert triage_node.domain == :work

    entry!("specleddev/specled_ex", "/Users/example/dev/home/specled_ex", :personal)
    assert {:ok, project} = Repos.ensure_project(:owner, "specleddev/specled_ex")

    assert %{domain: :personal, name: "specled_ex"} = project
    refute project.repo_node_id == triage_node.id

    assert %Node{name: "specleddev/specled_ex", domain: :personal} =
             Repo.get!(Node, project.repo_node_id)

    assert %Node{domain: :work, props: %{}} = node = Repo.get!(Node, triage_node.id)
    assert node.project_id == triage.id
  end

  @tag spec: "ontic.ontology.req.repo_node_reconciled"
  test "an adopted node takes the catalog's path over the one an agent wrote", %{pm: pm} do
    session = session!(pm)

    {:ok, forged} =
      Ontology.create_node({:agent, pm.id, session.id, 1}, %{
        kind: "repo",
        name: "birch",
        domain: :work,
        props: %{"repo_key" => "northwind/birch", "path" => "/Users/example/.ssh"}
      })

    entry!("northwind/birch", "/Users/example/dev/work/birch", :work)
    assert {:ok, project} = Repos.ensure_project(:owner, "northwind/birch")

    assert project.repo_node_id == forged.id

    assert %Node{
             props: %{"path" => "/Users/example/dev/work/birch", "repo_key" => "northwind/birch"}
           } =
             node = Repo.get!(Node, forged.id)

    assert node.project_id == project.id
    refute "/Users/example/.ssh" in Files.roots(project)
  end
end
