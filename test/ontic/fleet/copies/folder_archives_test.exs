defmodule Ontic.Fleet.Copies.FolderArchivesTest do
  # The folders of agents that the owner picked, each as one archive.
  use Ontic.DataCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.platform.copy_folders"

  import Ontic.RuntimeCase, only: [eventually: 1]
  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{ExternalSessions, Instances, Paths, TestEnv}
  alias Ontic.Fleet.Copies.{Check, Commits, Files, FolderArchives, Folders}
  alias Ontic.Fleet.Copies.{Inventory, Preparing, Room, Teardown}
  alias Ontic.Harness.Antigravity
  alias Ontic.Repos.Catalog
  alias OnticWeb.LinkedTeardown

  @both [:work, :personal]

  setup do
    %{triage: triage, pm: pm} = Ontic.ToolsHelpers.seed!()
    root = Ontic.TestTmp.dir!("folders")
    state = Path.join(root, "state")
    TestEnv.put(Paths, Keyword.put(Ontic.Env.fetch!(Paths), :state, state))
    TestEnv.put(ExternalSessions, home: root)
    TestEnv.put(Antigravity, home: Path.join(root, ".gemini"))
    TestEnv.put(Room, free: fn -> 100_000_000_000 end)
    TestEnv.put(Instances.Config, domains: @both, lifetime: :temporary)
    TestEnv.put(Check, name: __MODULE__.Check)
    start_supervised!({Task.Supervisor, name: __MODULE__.Tasks})
    start_supervised!({Check, name: __MODULE__.Check, callers: [self()], tasks: __MODULE__.Tasks})
    :sys.get_state(__MODULE__.Check)

    folder = Path.join(state, "threads/#{triage.slug}--#{Ecto.UUID.generate()}")
    write!(folder, "notes.md", "The tide table")
    write!(folder, "a b/- odd ünï.txt", "odd")
    File.write!(Path.join(state, "preparing-for-end"), "")
    {:ok, state: state, root: root, folder: folder, domain: triage.domain, triage: triage, pm: pm}
  end

  defp write!(dir, name, text) do
    path = Path.join(dir, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  defp git!(dir, args) do
    who = ["-c", "user.name=Jo", "-c", "user.email=jo@example.com", "-c", "commit.gpgsign=false"]
    {_out, 0} = System.cmd("git", who ++ ["-C", dir | args], stderr_to_stdout: true)
  end

  defp ask(domains \\ @both), do: Files.next("annex", domains, [], Files.kinds()).key

  test "one the owner picked goes as an archive with every path", ctx do
    %{folder: folder, domain: domain} = ctx
    File.ln_s!("/etc/hosts", Path.join(folder, "hosts"))
    write!(folder, "app/node_modules/x/index.js", "made")
    write!(folder, "app/package.json", "{}")
    assert [%{name: ^folder, made: 1, clones: 0}] = Folders.look([])
    assert FolderArchives.all() == []

    :ok = Folders.pick!([folder, "/etc"])
    assert Folders.look([]) == []
    assert [%{key: "folder:threads/" <> _ = key, domain: ^domain} = item] = FolderArchives.all()
    assert ask() == nil
    assert Files.find(key, @both) == {:error, :gone}

    assert {:ok, ^key, sha} = Inventory.read(item)
    assert {:ok, ^key, ^sha} = Inventory.read(item)
    assert ask() == key
    assert ask(@both -- [domain]) == nil
    assert Files.find(key, @both -- [domain]) == {:error, :closed}
    assert {:ok, %{path: tar}} = Files.find(key, @both)

    out = Path.join(ctx.root, "out")
    File.mkdir_p!(out)
    {_out, 0} = System.cmd("tar", ["-xf", tar, "-C", out])
    there = Path.join(out, Path.relative_to(folder, ctx.state))
    assert File.read!(Path.join(there, "a b/- odd ünï.txt")) == "odd"
    assert File.read_link!(Path.join(there, "hosts")) == "/etc/hosts"
    assert File.exists?(Path.join(there, "app/package.json"))
    refute File.exists?(Path.join(there, "app/node_modules"))

    # Written to again, so that archive is of something else and is not offered.
    write!(folder, "notes.md", "The tide table of March")
    assert ask() == nil
    assert {:ok, ^key, other} = Inventory.read(hd(FolderArchives.all()))
    assert other != sha
    assert ask() == key
    :ok = Preparing.stop()
    assert Folders.picked() == []
    refute File.exists?(Path.join(ctx.state, "folder-archives"))
    assert File.read!(Path.join(folder, "notes.md")) =~ "March"
  end

  test "a checkout with a remote counts as Git, and one without goes as files", ctx do
    clone = Path.join(ctx.folder, "birch")
    alone = Path.join(ctx.folder, "alone")
    for dir <- [clone, alone], do: git!(ctx.root, ["init", "-q", "-b", "main", dir])
    git!(clone, ["remote", "add", "origin", Path.join(ctx.root, "none.git")])
    write!(clone, "a.txt", "one")
    write!(alone, "b.txt", "two")

    walk = Folders.walk(ctx.folder)
    assert walk.clones == [clone]
    paths = Enum.map(walk.files, &elem(&1, 0))
    assert Path.join(alone, "b.txt") in paths
    refute Path.join(clone, "a.txt") in paths
    assert %{kind: :changes, name: ^clone} = Enum.find(Commits.look(), &(&1.repo == clone))
  end

  test "one with a name that no key holds stays in what would be lost, and is never picked",
       ctx do
    odd = Path.join(ctx.state, "projects/Tide tables")
    dotted = Path.join(ctx.state, "projects/tides.v2")
    for dir <- [odd, dotted], do: write!(dir, "a.txt", "one")
    assert %{kind: :folder_name} = Enum.find(Folders.look([]), &(&1.name == odd))
    :ok = Folders.pick!([odd, dotted])
    assert Folders.picked() == [dotted]
    assert [%{key: "folder:projects/tides.v2"}] = FolderArchives.all()
    :ok = Check.start()
    :ok = Check.look(DateTime.utc_now())
    assert eventually(fn -> Enum.any?(Teardown.status().lost, &(&1.kind == :folder_name)) end)
    line = Enum.find(Teardown.status().lost, &(&1.kind == :folder_name))
    assert line.words == "Ontic cannot copy a folder of agents with such a name: #{odd}."
  end

  test "a board and the folder of agents without a project count too, each with its owner", ctx do
    board = Path.join(ctx.state, "boards/#{ctx.triage.id}")
    own = Path.join(ctx.state, "chief")
    for dir <- [board, own], do: write!(dir, "a.txt", "one")
    listed = Map.new(Folders.look([]), &{&1.name, &1.title})
    assert listed[board] == ctx.triage.name
    assert listed[ctx.folder] == nil
    assert Map.fetch!(listed, own) == nil

    session = session!(ctx.pm, %{status: :idle, turn: 0, title: "Count the boats"})
    helper = Path.join(ctx.state, "helpers/gone--#{session.id}")
    assert %{title: "Count the boats", domain: domain} = Folders.owner(helper)
    assert domain == session.domain
  end

  test "the Git line of a checkout without a remote goes once its folder is copied", ctx do
    alone = Path.join(ctx.folder, "alone")
    git!(ctx.root, ["init", "-q", "-b", "main", alone])
    git!(alone, ["commit", "-q", "--allow-empty", "-m", "Start"])
    write!(alone, "b.txt", "two")
    other = Path.join(ctx.root, "elsewhere")
    git!(alone, ["worktree", "add", "-q", "-b", "side", other])
    write!(other, "c.txt", "three")
    Catalog.put_for_test(%{repo_key: "alone", display_name: "alone", domain: :work, path: alone})

    :ok = Check.start()

    lost = fn ->
      Enum.map(Teardown.status().lost, fn group ->
        {group.kind, Enum.map(group.items, & &1[:name])}
      end)
    end

    :ok = Check.look(DateTime.utc_now())
    assert eventually(fn -> {:branch, ["main", "side"]} in lost.() end)
    :ok = Folders.pick!([ctx.folder])
    # What the other worktree has is not in that folder.
    assert {:changes, [other]} in lost.()
    refute Enum.any?(lost.(), &(elem(&1, 0) in [:branch, :folder]))
  end

  test "what cannot be packed is named, and not tried again and again", ctx do
    shut = Path.join(ctx.folder, "shut")
    write!(shut, "x.txt", "x")
    File.chmod!(shut, 0o000)
    on_exit(fn -> File.chmod!(shut, 0o700) end)
    :ok = Folders.pick!([ctx.folder])
    [item] = FolderArchives.all()
    assert {:error, "Ontic could not pack the folder."} = FolderArchives.make(item)
    assert [failed] = Path.wildcard(Path.join(ctx.state, "folder-archives/*"))
    assert failed =~ ".failed"

    File.chmod!(shut, 0o700)
    [item] = FolderArchives.all()
    assert {:ok, _tar} = FolderArchives.make(item)

    TestEnv.put(Room, free: fn -> 1_000 end)
    write!(ctx.folder, "more.txt", "more")
    [item] = FolderArchives.all()
    assert {:error, "This machine has too little" <> _} = FolderArchives.make(item)
  end

  test "the owner's tap takes only folders of agents, while the machine is prepared", ctx do
    tap = %{"set" => "folders", "names" => [ctx.folder, ctx.root]}
    assert {:ok, _answer} = LinkedTeardown.run(tap)
    assert Folders.picked() == [ctx.folder]
    :ok = Preparing.stop()
    assert {:error, %{base: _why}} = LinkedTeardown.run(tap)
  end
end
