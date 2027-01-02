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
          {"own/letters", [:work], "set it on the machine itself."},
          {"loose", [:work], "set it on the machine itself."},
          {"gone", [:work, :personal], "That folder is not there"}
        ] do
      request = request(Path.join(c.root, folder))
      # The offer says it first, before the asking machine makes anything.
      assert {:cannot, said} = Setup.offer(request, domains)
      assert said =~ why
      assert {:refused, ^said} = run(request, domains)
      refute Projects.get_by_slug(request["slug"], as: :owner)
    end

    assert {:refused, _closed} = run(request("/etc"), [:work, :personal])
  end

  test "a link for one domain makes no project in a folder on the way to its own", c do
    assert {:refused, why} = run(request(c.root), [:work])
    assert why =~ "on the machine itself"

    # One of its own with a project of the other domain inside.
    inside = %{name: "Plum", domain: :personal, workdir: Path.join(c.root, "work/quay")}
    {:ok, _} = Projects.create(:owner, Map.put(inside, :slug, request(c.root)["slug"]))

    for dir <- ~w(work WORK work/QUAY) do
      assert {:cannot, ^why} = Setup.offer(request(Path.join(c.root, dir)), [:work])
      assert {:refused, ^why} = run(request(Path.join(c.root, dir)), [:work])
    end
  end

  test "a link for one domain makes no project in the vault or around it", c do
    vault = Path.join(c.root, "work/vault")
    File.mkdir_p!(vault)
    env = Ontic.Env.get(Ontic.Paths, [])
    Ontic.TestEnv.put(Ontic.Paths, Keyword.put(env, :vault, vault))

    for folder <- [vault, Path.join(c.root, "work"), c.root] do
      request = request(folder)
      assert {:refused, _why} = run(request, [:work])
      refute Projects.get_by_slug(request["slug"], as: :owner)
    end

    assert {:refused, why} = run(request(Path.join(c.root, "work")), [:work])
    assert why =~ "cannot be used over this link"

    root = c.root
    request = request(root, %{"no_pm" => true})
    assert {:ok, %{workdir: ^root}, _note} = run(request, [:work, :personal])
  end

  defp run(request, domains), do: Setup.run(request, domains, :owner, "annex")
end
