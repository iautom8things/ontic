defmodule Ontic.Repos.BrowserTest do
  use Ontic.DataCase, async: true

  @moduletag :repos
  @moduletag :bw
  @moduletag spec: "ontic.web.project.req.folder_browser"

  alias Ontic.{Paths, Projects, Repos}
  alias Ontic.Repos.Browser

  # Beside the checkout, since the folders for temporary files are closed.
  setup do
    root = Path.join(File.cwd!(), ".browser-test-#{System.unique_integer([:positive])}")
    File.mkdir!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    rules = [{Path.join(root, "own"), :personal}, {Path.join(root, "work"), :work}]

    Ontic.ToolsHelpers.put_env(Repos,
      roots: [root],
      domain_rules: rules,
      work_owners: ["northwind"]
    )

    for name <- ~w(own work), do: File.mkdir!(Path.join(root, name))
    %{root: root, own: Path.join(root, "own"), work: Path.join(root, "work")}
  end

  defp folder!(parent, name) do
    path = Path.join(parent, name)
    File.mkdir_p!(path)
    path
  end

  defp repo!(parent, name, remote) do
    path = folder!(parent, name)
    git = folder!(path, ".git")
    File.write!(Path.join(git, "HEAD"), "ref: refs/heads/feat/tide\n")
    url = "[remote \"origin\"]\n  url = git@github.com:#{remote}.git\n"
    File.write!(Path.join(git, "config"), url)
    path
  end

  defp names(path, opts \\ []) do
    {:ok, listing} = Browser.list(path, opts)
    Enum.map(listing.entries, & &1.name)
  end

  defp entry(path, name, opts \\ []) do
    {:ok, listing} = Browser.list(path, opts)
    Enum.find(listing.entries, &(&1.name == name))
  end

  test "~ and no path open the home folder" do
    home = Paths.home()

    for path <- [nil, "", "~", "~/"] do
      assert {:ok, %{folder: folder, crumbs: [crumb]}} = Browser.list(path, max: 1)
      assert %{path: ^home, display_path: "~", name: "~", domain: nil} = folder
      assert crumb == %{name: "~", path: home}
    end
  end

  test "a folder lists its folders by name, with hidden ones only when asked", c do
    for name <- ~w(Beta alpha .cache), do: folder!(c.own, name)
    File.write!(Path.join(c.own, "notes.md"), "")

    assert names(c.own) == ~w(alpha Beta)
    assert names(c.own, show_hidden: true) == ~w(.cache alpha Beta)

    {:ok, listing} = Browser.list(c.own)
    assert [%{path: root}, %{name: "own"}] = Enum.take(listing.crumbs, -2)
    assert root == c.root
    refute listing.cut?
  end

  test "a repo shows its branch, remote, board, specs and domain", c do
    path = repo!(c.work, "cedar", "northwind/cedar")
    folder!(path, ".spec")
    heads = folder!(path, ".git/refs/heads")
    File.write!(Path.join(heads, "beadwork"), String.duplicate("a", 40) <> "\n")

    assert %{
             git?: true,
             branch: "feat/tide",
             remote: "github.com/northwind/cedar",
             bw?: true,
             spec?: true,
             domain: :work,
             already_in_ontic?: false
           } = entry(c.work, "cedar")

    folder!(c.work, "plain")

    assert %{git?: false, branch: nil, remote: nil, bw?: false, spec?: false} =
             entry(c.work, "plain")
  end

  test "a folder that no rule places has no domain", c do
    folder!(c.root, "loose")
    repo!(c.root, "loose-repo", "someone/thing")
    folder!(c.work, "plain")
    repo!(c.work, "hobby", "someone/hobby")

    assert entry(c.root, "loose").domain == nil
    assert entry(c.root, "loose-repo").domain == nil
    assert entry(c.root, "own").domain == :personal
    assert entry(c.work, "plain").domain == :work
    # The owner of its remote is not one of work, and what lies in it is the repo's.
    assert entry(c.work, "hobby").domain == :personal
    folder!(c.work, "hobby/src")
    assert entry(Path.join(c.work, "hobby"), "src").domain == :personal
  end

  test "a repo without a remote among the work folders is work, unless a rule or a board says else",
       c do
    assert {:ok, %{git?: true, domain: :work}, nil} =
             Browser.create_folder(c.work, "begun", git: true)

    begun = Path.join(c.work, "begun")
    folder!(begun, "src")
    assert entry(c.work, "begun").domain == :work
    assert entry(begun, "src").domain == :work

    # A remote that names no owner is a remote all the same.
    elsewhere = repo!(c.work, "elsewhere", "someone/else")

    File.write!(
      Path.join(elsewhere, ".git/config"),
      "[remote \"origin\"]\n  url = /mnt/else.git\n"
    )

    assert entry(c.work, "elsewhere").domain == :personal
    assert {:ok, %{domain: :personal}, nil} = Browser.create_folder(c.own, "mine", git: true)

    Ontic.ToolsHelpers.put_env(Ontic.Bw, boards: [{begun, :personal}], impl: Ontic.Bw.Forbidden)
    assert entry(c.work, "begun").domain == :personal
    assert entry(begun, "src").domain == :personal
  end

  test "an open project marks its folder and every checkout of its repo", c do
    n = System.unique_integer([:positive])
    plain = folder!(c.own, "plain")
    one = repo!(c.own, "one", "someone/tide-#{n}")
    repo!(c.own, "two", "someone/tide-#{n}")
    folder!(c.own, "free")
    fields = %{slug: "plain-#{n}", name: "Plain #{n}", domain: :personal, workdir: plain}
    {:ok, _project} = Projects.create(:owner, fields)
    {:ok, meta} = Repos.GitMeta.read(one)
    entry = Map.put(meta, :domain, :personal)
    {:ok, _project} = Repos.ensure_project(:owner, meta.repo_key, entry: entry)

    {:ok, listing} = Browser.list(c.own)
    marked = for entry <- listing.entries, entry.already_in_ontic?, do: entry.name
    assert marked == ~w(one plain two)
  end

  test "private folders, other places and links stay closed", c do
    folder!(c.own, ".ssh")
    folder!(c.own, "real/inside")
    File.ln_s!(Path.join(c.own, "real"), Path.join(c.own, "alias"))
    File.ln_s!("/etc", Path.join(c.own, "out"))

    assert names(c.own, show_hidden: true) == ~w(real)

    for path <- [
          "/etc",
          "/",
          Path.join(c.own, ".ssh"),
          Path.join(c.own, "../../../../../../../../etc"),
          Paths.config_dir(),
          Path.join(Paths.home(), "Documents"),
          Path.join(Paths.home(), "documents")
        ] do
      assert {:error, "Ontic does not open that folder." <> _} = Browser.list(path)

      assert {:error, "Ontic does not open that folder." <> _} =
               Browser.create_folder(path, "new")
    end

    for path <- ["alias", "alias/inside", "out", "gone", "real\0"] do
      path = Path.join(c.own, path)
      assert {:error, "That folder is not there" <> _} = Browser.list(path)
      assert {:error, "That folder is not there" <> _} = Browser.create_folder(path, "new")
    end

    assert {:error, "Type a full path" <> _} = Browser.list("own")
  end

  test "a list that is cut says so", c do
    for n <- 1..4, do: folder!(c.own, "f#{n}")
    assert {:ok, %{cut?: false, entries: [_, _, _, _]}} = Browser.list(c.own, max: 4)
    assert {:ok, %{cut?: true, entries: [%{name: "f1"}, _, _]}} = Browser.list(c.own, max: 3)
  end

  test "a repo whose disk does not answer holds up no other folder and has no domain", c do
    folder!(c.own, "after")
    stuck = repo!(c.own, "stuck", "someone/stuck")
    fifo = Ontic.StuckRead.hold!(Path.join(stuck, ".git"))

    assert {:ok, %{entries: [%{name: "after"}, entry]}} = Browser.list(c.own)
    assert %{name: "stuck", git?: true, branch: nil, domain: nil} = entry
    Ontic.StuckRead.release!(fifo)
  end

  test "a new folder is made once, by a plain name", c do
    assert {:ok, %{name: "new one", git?: false, domain: :personal}, nil} =
             Browser.create_folder(c.own, " new one ")

    assert File.dir?(Path.join(c.own, "new one"))

    assert {:error, "new one is there already." <> _} =
             Browser.create_folder(c.own, "new one", git: true)

    refute File.exists?(Path.join(c.own, "new one/.git"))

    for name <- [
          "",
          "  ",
          ".",
          "..",
          ".hidden",
          "a/b",
          "../up",
          "/etc/x",
          "a\0b",
          "a\nb",
          nil,
          <<255>>
        ] do
      assert {:error, _why} = Browser.create_folder(c.own, name)
    end

    assert {:error, "Ontic does not open" <> _} = Browser.create_folder(c.own, "credentials")
    assert File.ls!(c.own) == ["new one"]
  end

  test "Git and the board are set up with the name as one argument", c do
    bin = folder!(c.root, "bin")
    said = Path.join(c.root, "said")
    bw = Path.join(bin, "bw")
    File.write!(bw, "#!/bin/sh\nprintf '%s\\n' \"$@\" > '#{said}'\n")
    File.chmod!(bw, 0o755)
    Ontic.ToolsHelpers.put_env(Ontic.Bw.CLI, env: [{"PATH", "#{bin}:/usr/bin:/bin"}])
    name = "a; touch $(x) 'b'"

    assert {:ok, %{git?: true, bw?: false}, nil} =
             Browser.create_folder(c.own, "only-git", git: true)

    refute File.exists?(said)

    assert {:ok, %{git?: true, path: path}, nil} = Browser.create_folder(c.own, name, bw: true)
    assert File.read!(said) == "-C\n#{path}\ninit\n"
    assert Enum.sort(File.ls!(c.own)) == [name, "only-git"]

    File.write!(bw, "#!/bin/sh\nexit 1\n")
    assert {:ok, %{git?: true}, note} = Browser.create_folder(c.own, "no-board", bw: true)
    assert note == "no-board was made, but its ticket board could not be set up."
  end
end
