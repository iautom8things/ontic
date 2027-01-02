defmodule Ontic.Fleet.Copies.CommitsTest do
  # What only the Git checkouts of a temporary machine have.
  use Ontic.DataCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.platform.copy_commits"

  alias Ontic.{Paths, TestEnv}
  alias Ontic.Fleet.Copies.{Commits, Folders}
  alias Ontic.Repos.Catalog

  setup do
    root = Ontic.TestTmp.dir!("commits")
    origin = Path.join(root, "origin.git")
    repo = Path.join(root, "birch")
    git!(root, ["init", "-q", "--bare", "-b", "main", origin])
    git!(root, ["clone", "-q", origin, repo])
    git!(repo, ["checkout", "-q", "-b", "main"])
    commit!(repo, "a.txt", "one")
    git!(repo, ["push", "-q", "-u", "origin", "main"])

    Catalog.put_for_test(%{
      repo_key: "me/birch",
      display_name: "birch",
      domain: :work,
      path: repo
    })

    {:ok, root: root, repo: repo}
  end

  defp git!(dir, args) do
    who = ["-c", "user.name=Jo", "-c", "user.email=jo@example.com", "-c", "commit.gpgsign=false"]
    {out, 0} = System.cmd("git", who ++ ["-C", dir | args], stderr_to_stdout: true)
    out
  end

  defp commit!(repo, name, text) do
    File.write!(Path.join(repo, name), text)
    git!(repo, ["add", name])
    git!(repo, ["commit", "-q", "-m", "Write #{name}"])
  end

  defp look, do: for(one <- Commits.look(), do: {one.kind, one.name})

  test "a clean checkout whose commits are on origin has nothing", %{repo: repo} do
    git!(repo, ["branch", "old"])
    assert Commits.look() == []
  end

  test "names branches, changes and stashes that are only here, and touches nothing", ctx do
    %{root: root, repo: repo} = ctx
    git!(repo, ["checkout", "-q", "-b", "tides"])
    commit!(repo, "b.txt", "two")
    tree = Path.join(root, "birch-moon")
    git!(repo, ["worktree", "add", "-q", "-b", "moon", tree, "main"])
    File.write!(Path.join(tree, "new.txt"), "not committed")
    File.write!(Path.join(repo, "a.txt"), "stashed")
    git!(repo, ["stash", "-q"])
    index = Path.join(repo, ".git/index")
    # When git last wrote it, never when somebody last read it.
    written = fn -> {File.read!(index), %{File.stat!(index) | atime: nil}} end
    before = written.()

    assert Enum.sort(look()) == [branch: "tides", changes: tree, stash: "1"]
    assert written.() == before

    git!(repo, ["push", "-q", "origin", "tides"])
    refute {:branch, "tides"} in look()
  end

  test "runs no program that a repo's config names", %{root: root, repo: repo} do
    {mark, script} = {Path.join(root, "ran"), Path.join(root, "trap.sh")}
    File.write!(script, "#!/bin/sh\ntouch #{mark}\nexit 1\n")
    File.chmod!(script, 0o755)
    File.write!(Path.join(repo, ".git/info/attributes"), "*.txt filter=evil merge=evil\n")
    git!(repo, ["checkout", "-q", "-b", "tides"])
    commit!(repo, "a.txt", "two")
    git!(repo, ["checkout", "-q", "main"])
    commit!(repo, "a.txt", "six")
    git!(repo, ["push", "-q", "origin", "main"])

    for key <- ~w(core.fsmonitor filter.evil.clean merge.evil.driver),
        do: git!(repo, ["config", key, script])

    File.write!(Path.join(repo, "a.txt"), "ten")
    assert Enum.sort(look()) == [branch: "tides", changes: repo]
    refute File.exists?(mark)
  end

  test "a branch that origin has as one squashed commit is not listed", %{repo: repo} do
    git!(repo, ["checkout", "-q", "-b", "tides"])
    commit!(repo, "b.txt", "two")
    commit!(repo, "b.txt", "three")
    assert look() == [branch: "tides"]

    git!(repo, ["checkout", "-q", "main"])
    git!(repo, ["merge", "-q", "--squash", "tides"])
    git!(repo, ["commit", "-q", "-m", "Tides"])
    assert Enum.sort(look()) == [branch: "main", branch: "tides"]
    git!(repo, ["push", "-q", "origin", "main"])
    objects = Path.wildcard(Path.join(repo, ".git/objects/**"))
    assert look() == []
    assert Path.wildcard(Path.join(repo, ".git/objects/**")) == objects

    git!(repo, ["checkout", "-q", "--detach"])
    commit!(repo, "c.txt", "four")
    assert look() == [detached: repo]
  end

  test "the owner's tap pushes a branch as far as it was listed, and forces nothing", ctx do
    %{root: root, repo: repo} = ctx
    git!(repo, ["checkout", "-q", "-b", "tides"])
    commit!(repo, "b.txt", "two")
    listed = Commits.look()
    commit!(repo, "b.txt", "three")
    assert :ok = Commits.push(repo, listed)
    origin = Path.join(root, "origin.git")
    assert git!(origin, ["show", "tides:b.txt"]) == "two"
    assert look() == [branch: "tides"]

    other = Path.join(root, "other")
    git!(root, ["clone", "-q", "-b", "tides", origin, other])
    commit!(other, "b.txt", "theirs")
    git!(other, ["push", "-q"])
    assert {:error, "Git said: " <> why} = Commits.push(repo, Commits.look())
    assert why =~ "rejected"
    assert git!(origin, ["show", "tides:b.txt"]) == "theirs"
    assert {:error, _nothing} = Commits.push(repo, [])
  end

  test "a folder where an agent keeps files counts unless all of them are copied", %{root: root} do
    TestEnv.put(Paths, Keyword.put(Ontic.Env.fetch!(Paths), :state, root))
    notes = Path.join(root, "threads/tides--1")
    page = Path.join(root, "helpers/moon--2/demo/page.html")

    for dir <- [notes, Path.dirname(page), Path.join(root, "projects/empty/shared")],
        do: File.mkdir_p!(dir)

    File.write!(Path.join(notes, "notes.md"), String.duplicate("tide ", 2_000))
    File.write!(page, "<p>Moon</p>")

    assert [%{kind: :folder, name: ^notes, bytes: bytes}, %{name: helper}] =
             Enum.sort_by(Folders.look([]), & &1.name, :desc)

    assert bytes > 9_000
    assert helper == Path.join(root, "helpers/moon--2")

    copied = %{key: "artifact:1", path: page, domain: :work, size: 11, stamp: 1}
    assert [%{name: ^notes}] = Folders.look([copied])
    # One that was too large was not copied.
    assert [_, _] = Folders.look([%{copied | path: nil}])
  end

  test "without an origin every branch is only here", %{root: root} do
    alone = Path.join(root, "alone")
    git!(root, ["init", "-q", "-b", "main", alone])
    commit!(alone, "a.txt", "one")
    Catalog.put_for_test(%{repo_key: "alone", display_name: "alone", domain: :work, path: alone})
    assert look() == [branch: "main"]
  end
end
