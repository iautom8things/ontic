Code.require_file("../ontic/worktrees/fixtures.exs", __DIR__)
Code.require_file("../ontic/workers/helpers.exs", __DIR__)

defmodule Ontic.Host.WorktreesHostTest do
  # Ontic.Worktrees with the real git, and the real wt where the host has
  # it (make gates-host), in temp repos with no remote. HOME is the tier's
  # tmp HOME, so git reads no user config; each commit names its author on
  # the command line. Sessions run on the fake harness.
  use Ontic.RuntimeCase, async: false

  import Ontic.WorkersHelpers, only: [boards!: 1]
  import Ontic.WorktreeFixtures, only: [made!: 2, project!: 1]

  alias Ontic.{Repo, Threads, Workers, Worktrees}
  alias Ontic.Sessions.Session

  @moduletag :host
  @moduletag timeout: 180_000

  setup do
    {root, 0} = System.cmd("pwd", ["-P"], cd: Ontic.TestTmp.dir!("worktrees-host"))
    {:ok, root: String.trim(root)}
  end

  defp git!(repo, args) do
    {out, 0} =
      System.cmd(
        "git",
        ["-c", "user.name=Ontic", "-c", "user.email=ontic@example.invalid" | args],
        cd: repo,
        stderr_to_stdout: true
      )

    out
  end

  defp repo!(root, name, files) do
    repo = Path.join(root, name)
    File.mkdir_p!(repo)
    git!(repo, ["init", "-q", "-b", "main"])

    for {path, contents} <- files do
      File.mkdir_p!(Path.dirname(Path.join(repo, path)))
      File.write!(Path.join(repo, path), contents)
    end

    git!(repo, ["add", "-A"])
    git!(repo, ["commit", "-q", "-m", "one commit"])
    repo
  end

  defp worktrees(repo) do
    repo
    |> git!(["worktree", "list", "--porcelain"])
    |> String.split("\n\n", trim: true)
    |> Enum.map(fn entry ->
      lines = String.split(entry, "\n", trim: true)

      path =
        Enum.find_value(
          lines,
          &(String.starts_with?(&1, "worktree ") && String.replace_prefix(&1, "worktree ", ""))
        )

      branch =
        Enum.find_value(
          lines,
          &(String.starts_with?(&1, "branch ") && String.replace_prefix(&1, "branch ", ""))
        )

      {path, branch}
    end)
  end

  @tag spec: "ontic.workers.worktree_made_by_wt_or_git"
  @tag spec: "ontic.workers.scenario.git_fallback_on_host"
  test "without wt, git worktree add makes the worktree once", %{root: root} do
    demo = repo!(root, "demo", %{"README.md" => "demo\n"})
    path = Path.join(root, "demo-ont-12")

    assert Worktrees.ensure(demo, "ont-12") == {:ok, path}
    assert {path, "refs/heads/ont-12"} in worktrees(demo)
    assert Worktrees.registered(demo, "ont-12") == path
    assert Worktrees.ensure(demo, "ont-12") == {:ok, path}
    assert length(worktrees(demo)) == 2
  end

  @wt System.find_executable("wt")

  # wt keeps what it puts away under its HOME.
  defp real_wt!(home) do
    Ontic.TestEnv.put(Worktrees,
      env: [{"HOME", home}, {"PATH", "#{Path.dirname(@wt)}:/usr/bin:/bin"}]
    )
  end

  @tag spec: "ontic.workers.worktree_made_by_wt_or_git"
  @tag spec: "ontic.worktrees.put_away"
  @tag spec: "ontic.workers.scenario.wt_on_host"
  if is_nil(@wt), do: @tag(skip: "no wt on this host")

  test "wt makes a worktree, puts it away and brings it back with its branch and files", %{
    root: root
  } do
    real_wt!(root)
    demo = repo!(root, "demo", %{"README.md" => "demo\n"})
    path = Path.join(root, "demo-ont-13")

    assert Worktrees.ensure(demo, "ont-13") == {:ok, path}
    git!(path, ["checkout", "-q", "-b", "fix/other"])
    File.write!(Path.join(path, "notes.txt"), "mine\n")

    # wt leaves a worktree somebody used today.
    assert :ok = Worktrees.sweep(demo)
    assert File.dir?(path)

    assert :ok = Worktrees.remove(path)
    refute File.exists?(path)
    assert [%{path: ^demo}] = Worktrees.Inventory.list(demo)

    assert :ok = Worktrees.bring_back(path, demo, "ont-13")
    assert {path, "refs/heads/fix/other"} in worktrees(demo)
    assert File.read!(Path.join(path, "notes.txt")) == "mine\n"

    # Nothing was put away this time, so it is made again from the branch given.
    git!(demo, ["worktree", "remove", "--force", path])
    assert :ok = Worktrees.bring_back(path, demo, "ont-13")
    assert {path, "refs/heads/ont-13"} in worktrees(demo)
    refute File.exists?(Path.join(path, "notes.txt"))
  end

  @tag spec: "ontic.worktrees.bound_launch"
  @tag spec: "ontic.worktrees.scenario.detached_thread_wakes"
  if is_nil(@wt), do: @tag(skip: "no wt on this host")

  test "a thread in a detached worktree starts again on its commit after wt put it away", %{
    root: root
  } do
    real_wt!(root)
    demo = repo!(root, "demo", %{"README.md" => "demo\n"})
    %{project: project, pm: pm} = project!(demo)

    {:ok, path} = Worktrees.ensure(demo, "ont-14")
    git!(path, ["checkout", "-q", "--detach"])
    git!(path, ["commit", "-q", "--allow-empty", "-m", "on no branch"])
    head = git!(path, ["rev-parse", "HEAD"])

    made!(project, path)
    {:ok, thread} = Threads.create_in_worktree(project, path, %{}, by: :owner)
    assert thread.worktree_branch == nil

    assert :ok = Worktrees.remove(path)
    refute File.exists?(path)

    id = start!(pm, thread_id: thread.id)
    assert Repo.get!(Session, id).cwd == path
    assert {path, nil} in worktrees(demo)
    assert git!(path, ["rev-parse", "HEAD"]) == head
  end

  @tag spec: "ontic.workers.worktree_made_by_wt_or_git"
  @tag spec: "ontic.workers.scenario.switched_branch_comes_back"
  if is_nil(@wt), do: @tag(skip: "no wt on this host")

  test "a ticket's worker started again gets the branch its agent had switched to" do
    %{root: root, boards: %{"triage" => repo}} =
      boards!(%{"triage" => [project: "triage", tickets: ["ont-15"]]})

    real_wt!(root)

    assert {:ok, %{worktree: path}} = Workers.start(Workers.owner(), "ont-15")
    assert {path, "refs/heads/ont-15"} in worktrees(repo)
    git!(path, ["checkout", "-q", "-b", "fix/other"])
    File.write!(Path.join(path, "notes.txt"), "mine\n")

    assert {:ok, _} = Workers.stop(Workers.owner(), "ont-15")
    assert :ok = Worktrees.remove(path)
    refute File.exists?(path)

    assert {:ok, %{worktree: ^path}} = Workers.start(Workers.owner(), "ont-15")
    assert {path, "refs/heads/fix/other"} in worktrees(repo)
    assert File.read!(Path.join(path, "notes.txt")) == "mine\n"
  end
end
