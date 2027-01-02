defmodule Ontic.Projects.SetupTest do
  # A project that starts in a folder of this machine, as a linked one asks for it.
  use Ontic.DataCase, async: true

  @moduletag :projects
  @moduletag spec: "ontic.agents.project_setup"

  alias Ontic.{Projects, Repos}
  alias Ontic.Projects.Setup

  # Beside the checkout, since the folders for temporary files are closed.
  setup do
    root = Path.join(File.cwd!(), ".setup-test-#{System.unique_integer([:positive])}")
    for name <- ~w(own/letters work/quay loose), do: File.mkdir_p!(Path.join(root, name))
    on_exit(fn -> File.rm_rf!(root) end)
    rules = [{Path.join(root, "own"), :personal}, {Path.join(root, "work"), :work}]
    Ontic.ToolsHelpers.put_env(Repos, roots: [root], domain_rules: rules, work_owners: [])
    %{root: root}
  end

  defp request(folder, fields \\ %{}) do
    slug = "plum-#{System.unique_integer([:positive])}"

    Map.merge(
      %{"slug" => slug, "name" => slug, "domain" => "work", "repo" => nil, "folder" => folder},
      fields
    )
  end

  test "the project works in the folder, and has a PM unless none is wanted", c do
    quay = Path.join(c.root, "work/quay")
    request = request(quay)
    assert :can = Setup.offer(request, [:work, :personal])
    assert {:ok, %{workdir: ^quay, domain: :work} = project, _note} = run(request, [:work])
    assert project.lead_agent_id
    # A second call finds the same one.
    assert {:ok, %{id: id}, _note} = run(request, [:work])
    assert id == project.id

    loose = Path.join(c.root, "loose")
    request = request(loose, %{"no_pm" => true})
    assert {:ok, %{workdir: ^loose, lead_agent_id: nil}, _note} = run(request, [:work, :personal])
  end

  test "a folder of the other domain, a closed one and one that is gone make no project", c do
    for {folder, domains, why} <- [
          {"own/letters", [:work, :personal], "is not for work projects."},
          {"own/letters", [:work], "That folder is not there"},
          {"gone", [:work, :personal], "That folder is not there"}
        ] do
      request = request(Path.join(c.root, folder))
      assert {:refused, said} = run(request, domains)
      assert said =~ why
      refute Projects.get_by_slug(request["slug"], as: :owner)
    end

    assert {:refused, _closed} = run(request("/etc"), [:work, :personal])
  end

  defp run(request, domains), do: Setup.run(request, domains, :owner, "annex")
end
