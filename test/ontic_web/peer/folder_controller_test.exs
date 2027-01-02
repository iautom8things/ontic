defmodule OnticWeb.Peer.FolderControllerTest do
  # The folders of the linked machine annex, which is this machine behind its own peer routes, so
  # both ends run.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.project.req.linked_folders"

  alias Ontic.{FleetStub, Projects, Repos}
  alias OnticWeb.{AgentEndpoint, LinkedFolders}

  setup do
    FleetStub.use_stub!()
    root = Path.join(File.cwd!(), ".folders-test-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)
    for name <- ~w(own/letters work/quay loose), do: File.mkdir_p!(Path.join(root, name))

    rules = [{Path.join(root, "own"), :personal}, {Path.join(root, "work"), :work}]

    Ontic.ToolsHelpers.put_env(Repos,
      roots: [root],
      domain_rules: rules,
      work_owners: ["northwind"]
    )

    %{root: root, own: Path.join(root, "own"), work: Path.join(root, "work")}
  end

  defp annex!(domains) do
    FleetStub.write_key!("homebox", "key-for-annex")
    FleetStub.link!("homebox", domains)

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      conn
      |> Plug.Conn.put_req_header("x-ontic-peer", "homebox")
      |> AgentEndpoint.call(AgentEndpoint.init([]))
    end)
  end

  defp names(path) do
    {:ok, listing} = LinkedFolders.read("annex", path)
    Enum.map(listing.entries, & &1.name)
  end

  test "a folder there reads as one here, and a new one is made there", c do
    File.mkdir_p!(Path.join(c.own, ".cache"))
    annex!([:work, :personal])

    for path <- [c.root, c.own],
        opts <- [[], [show_hidden: true]],
        do: assert(LinkedFolders.read("annex", path, opts) == Repos.Browser.list(path, opts))

    assert {:ok, %{name: "new", git?: true}, nil} =
             LinkedFolders.create("annex", c.own, "new", git: true)

    assert File.dir?(Path.join(c.own, "new/.git"))
    assert {:error, "new is there already." <> _} = LinkedFolders.create("annex", c.own, "new")
    assert {:error, "Ontic does not open" <> _} = LinkedFolders.read("annex", "/etc")
  end

  test "a link for one domain gets its folders alone, and the same words for the others", c do
    n = System.unique_integer([:positive])
    File.mkdir_p!(Path.join(c.work, "taken"))
    fields = %{slug: "taken-#{n}", name: "Taken #{n}", domain: :personal}
    {:ok, _} = Projects.create(:owner, Map.put(fields, :workdir, Path.join(c.work, "taken")))
    hobby = Path.join(c.work, "hobby")
    File.mkdir_p!(Path.join(hobby, ".git"))
    File.write!(Path.join(hobby, ".git/HEAD"), "ref: refs/heads/main\n")
    remote = "[remote \"origin\"]\n  url = git@github.com:someone/hobby.git\n"
    File.write!(Path.join(hobby, ".git/config"), remote)
    File.mkdir_p!(Path.join(hobby, "src"))
    File.mkdir_p!(Path.join(c.root, ".spec"))
    annex!([:work])

    assert names(c.root) == ["work"]
    assert names(c.work) == ["quay"]
    # Of what lies on the way it gets the name alone.
    assert {:ok, %{folder: %{domain: nil, spec?: false}}} = LinkedFolders.read("annex", c.root)

    {:error, gone} = LinkedFolders.read("annex", Path.join(c.root, "gone"))

    for path <-
          [c.own, Path.join(c.own, "letters"), Path.join(c.root, "loose")] ++
            [hobby, Path.join(hobby, "src"), Path.join(c.work, "taken")] do
      assert LinkedFolders.read("annex", path) == {:error, gone}
      assert LinkedFolders.create("annex", path, "new") == {:error, gone}
      refute File.exists?(Path.join(path, "new"))
    end

    assert {:error, "The link does not allow" <> _} = LinkedFolders.create("annex", c.root, "new")
    refute File.exists?(Path.join(c.root, "new"))
    assert {:ok, %{domain: :work}, nil} = LinkedFolders.create("annex", c.work, "new")

    assert {:ok, %{domain: :work, git?: true}, nil} =
             LinkedFolders.create("annex", c.work, "begun", git: true)

    assert names(c.work) == ~w(begun new quay)
  end

  test "a folder with one of the other domain inside is marked, and no spelling opens that one",
       c do
    Ontic.ToolsHelpers.put_env(Repos,
      roots: [c.root],
      domain_rules: [{c.own, :personal}, {Path.join(c.own, "office"), :work}],
      work_owners: []
    )

    for name <- ~w(office/desk garden), do: File.mkdir_p!(Path.join(c.own, name))
    annex!([:personal])

    assert {:ok, %{folder: own, entries: entries}} = LinkedFolders.read("annex", c.own)
    assert %{way_only?: true, domain: nil} = own
    assert Enum.map(entries, &{&1.name, &1.way_only?}) == [{"garden", false}, {"letters", false}]

    assert OnticWeb.NewProjectLive.Folders.refusal(:source, "annex", own, false) =~
             "on annex itself"

    for name <- ~w(office OFFICE OFFICE/desk office/Desk),
        do: assert({:error, _gone} = LinkedFolders.read("annex", Path.join(c.own, name)))

    # A new one can still go in it.
    assert {:ok, %{domain: :personal}, nil} = LinkedFolders.create("annex", c.own, "new")

    both = LinkedFolders.answer(%{"path" => c.own}, [:work, :personal])
    assert %{"way_only" => false, "domain" => :personal} = both["folder"]

    # Nor does a project start in a folder that has the vault inside.
    env = Ontic.Env.get(Ontic.Paths, [])
    Ontic.TestEnv.put(Ontic.Paths, Keyword.put(env, :vault, Path.join(c.own, "garden/vault")))
    garden = Path.join(c.own, "garden")
    assert {:ok, %{folder: %{way_only?: true}}} = LinkedFolders.read("annex", garden)
  end

  test "an older Ontic and one that only connects here are named in one sentence", c do
    annex!([:work, :personal])
    Ontic.Fleet.Store.update("annex", &Map.put(&1, :line, true))
    words = "annex only connects to this machine. Do that there."
    assert LinkedFolders.create("annex", c.own, "new") == {:error, words}
    assert {:ok, _listing} = LinkedFolders.read("annex", c.own)

    Ontic.Fleet.Store.update("annex", &Map.put(&1, :line, false))
    FleetStub.older!("annex")
    assert {:error, "annex runs an older Ontic" <> _} = LinkedFolders.read("annex", c.own)

    assert {:error, "annex runs an older Ontic" <> _} =
             LinkedFolders.create("annex", c.own, "new")

    refute File.exists?(Path.join(c.own, "new"))
  end
end
