defmodule Ontic.Projects.ClonesTest do
  # A repository that a project brings along to this machine (ontic.agents.project_clone).
  use Ontic.DataCase, async: true

  @moduletag :projects
  @moduletag spec: "ontic.agents.project_clone"

  import Ontic.RuntimeCase, only: [eventually: 1]
  import Ontic.ToolsHelpers, only: [put_env: 2, seed!: 0]

  alias Ontic.{FleetStub, Instances, Projects, TestTmp}
  alias Ontic.Projects.{Clones, Setup}
  alias Ontic.Repos.Catalog

  setup do
    FleetStub.use_stub!()
    on_exit(&Catalog.reset!/0)
    Catalog.reset!()
    seed!()
    root = TestTmp.physical_dir!("clones")
    put_env(Ontic.Repos, roots: [root], domain_rules: [{root, :work}], work_owners: ["northwind"])
    n = System.unique_integer([:positive])
    repo = "northwind/oak-#{n}"

    request = %{
      "slug" => "oak-#{n}",
      "name" => "Oak #{n}",
      "domain" => "work",
      "repo" => repo,
      "clone_url" => "https://github.com/#{repo}.git",
      "clone_bytes" => 2_000_000_000,
      "clone_id" => Ecto.UUID.generate()
    }

    clones!(&copy/2)
    %{root: root, path: Path.join(root, "oak-#{n}"), request: request}
  end

  defp clones!(clone, free_kb \\ 900_000_000) do
    df = "Filesystem 1024-blocks Used Available Capacity Mounted on\n"
    df = df <> "/dev/disk1 990000000 90000000 #{free_kb} 10% /\n"
    put_env(Clones, clone: clone, df: fn _paths, _timeout -> df end)
  end

  # What git clone leaves, without the network.
  defp copy(url, part) do
    TestTmp.board!(part, beadwork: false)
    {_, 0} = System.cmd("git", ["remote", "add", "origin", url], cd: part)
    :ok
  end

  # Writes a part of it and then waits.
  defp hang(test) do
    fn _url, part ->
      File.mkdir_p!(part)
      File.write!(Path.join(part, "half"), "x")
      send(test, {:half, part})
      receive do: (:never -> :ok)
    end
  end

  defp run(request), do: Setup.run(request, [:work], :owner, "annex")

  # The first answer after the clone.
  defp ended(request) do
    assert eventually(fn ->
             with answer when answer != :cloning <- run(request),
                  do: send(self(), {:ended, answer}),
                  else: (:cloning -> false)
           end)

    assert_received {:ended, answer}
    answer
  end

  test "the project is made once its repository is whole, and can go on from here", %{
    root: root,
    path: path,
    request: request
  } do
    assert Setup.offer(request, [:work]) == :clone
    assert File.ls!(root) == []
    assert run(request) == :cloning

    assert {:ok, project, _note} = ended(request)
    assert {project.workdir, project.repo_key} == {path, request["repo"]}
    assert {project.slug, project.name} == {request["slug"], request["name"]}
    assert File.ls!(root) == [Path.basename(path)]

    assert %{url: url, bytes: bytes} = Clones.source(project)
    assert url == request["clone_url"]
    assert bytes > 0
  end

  test "it needs room for the repository and 5 GB more, and says both numbers", %{
    request: request
  } do
    clones!(&copy/2, 6_800_000)
    words = "#{request["repo"]} needs 2.0 GB and #{Instances.name()} has 7.0 GB free."
    assert {:cannot, why} = Setup.offer(request, [:work])
    assert why == words <> " 5 GB must stay free."
    assert run(request) == {:refused, why}

    clones!(&copy/2, 6_900_000)
    assert Setup.offer(request, [:work]) == :clone
  end

  test "a clone that is stopped leaves nothing", %{root: root, request: request} do
    clones!(hang(self()))
    assert run(request) == :cloning
    assert_receive {:half, part}, 5_000
    assert run(request) == :cloning

    assert Clones.stop(request["clone_id"]) == :ok
    refute File.exists?(part)
    assert File.ls!(root) == []
    assert Clones.state(request["clone_id"]) == nil
    assert Projects.get_by_slug(request["slug"], as: :owner) == nil
  end

  test "a clone that fails leaves nothing, says why once and can be tried again", %{
    root: root,
    request: request
  } do
    clones!(fn _url, part ->
      File.mkdir_p!(Path.join(part, "half"))
      {:error, "Repository not found."}
    end)

    assert run(request) == :cloning
    assert ended(request) == {:refused, "Repository not found."}
    assert File.ls!(root) == []
    assert Projects.get_by_slug(request["slug"], as: :owner) == nil

    # Another repository than the one that was meant is not kept either.
    clones!(fn _url, part -> copy("https://github.com/northwind/elm.git", part) end)
    assert run(request) == :cloning
    assert {:refused, why} = ended(request)
    assert File.ls!(root) == []
    assert why =~ "is not #{request["repo"]}."
  end

  test "a folder of its name is never touched, and without an address nothing is cloned", %{
    path: path,
    request: request
  } do
    assert {:cannot, why} = Setup.offer(Map.delete(request, "clone_url"), [:work])
    assert why =~ "has no checkout of #{request["repo"]}"
    assert {:cannot, _why} = Setup.offer(%{request | "domain" => "personal"}, [:work])

    File.mkdir_p!(path)
    assert {:cannot, why} = Setup.offer(request, [:work])
    assert why =~ "has a folder #{Path.basename(path)} already, and it is not this repo."
  end

  test "only https and ssh addresses are cloned" do
    assert Clones.address("https://github.com/a/b.git") == "https://github.com/a/b.git"
    assert Clones.address("git@github.com:a/b.git") == "git@github.com:a/b.git"

    for url <- ["file:///a/b", "/a/b", "ext::sh -c x", "--upload-pack=x", "https://h/../b", nil],
        do: assert(Clones.address(url) == nil)
  end
end
