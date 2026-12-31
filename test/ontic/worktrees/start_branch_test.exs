Code.require_file("fixtures.exs", __DIR__)

defmodule Ontic.Worktrees.StartBranchTest do
  # Work that another machine pushed, read by real git from an origin beside it
  # (ontic.worktrees.start_branch, ontic.workers.pushed_work).
  use ExUnit.Case, async: true

  @moduletag :ops
  @moduletag timeout: 120_000

  import Ontic.WorktreeFixtures, only: [fake_wt!: 1, git_calls: 1]

  alias Ontic.Worktrees
  alias Ontic.Worktrees.Status

  setup do
    Ontic.TestEnv.mark_async()
    root = Ontic.TestTmp.physical_dir!("start-branch")
    home = Path.join(root, "home")
    File.mkdir_p!(home)
    # No wt on this PATH.
    env = [{"HOME", home}, {"GIT_CONFIG_NOSYSTEM", "1"}, {"PATH", "/usr/bin:/bin"}]
    Ontic.TestEnv.put(Worktrees, env: env)

    git!(root, ~w(init -q --bare -b main origin.git))
    there = clone!(root, "there")
    commit!(there, "one")
    git!(there, ~w(push -q origin main))
    here = clone!(root, "app")
    {:ok, root: root, here: here, there: there}
  end

  defp clone!(root, name) do
    git!(root, ["clone", "-q", "origin.git", name])
    Path.join(root, name)
  end

  defp git!(dir, args) do
    who = ["-c", "user.name=Ontic", "-c", "user.email=ontic@example.invalid"]
    {out, 0} = System.cmd("git", who ++ args, cd: dir, stderr_to_stdout: true)
    String.trim(out)
  end

  defp commit!(dir, text) do
    git!(dir, ["commit", "-q", "--allow-empty", "-m", text])
    head(dir)
  end

  defp head(dir), do: git!(dir, ~w(rev-parse HEAD))

  # A branch that the other clone made and pushed, with one commit of its own.
  defp pushed!(there, branch) do
    git!(there, ["switch", "-q", "-c", branch, "main"])
    sha = commit!(there, branch)
    git!(there, ["push", "-q", "origin", branch])
    sha
  end

  @tag spec: "ontic.worktrees.start_branch"
  test "a branch that is only on origin is taken from there, and a new one begins at the named one",
       %{here: here, there: there} do
    x = pushed!(there, "feat/x")
    assert {:ok, path, %{}} = Worktrees.ensure_detailed(here, "feat/x")
    assert head(path) == x

    y = pushed!(there, "feat/y")
    assert {:ok, path, meta} = Worktrees.ensure_detailed(here, "wk-1", from: "feat/y")
    assert {head(path), meta} == {y, %{}}
    assert git!(path, ~w(branch --show-current)) == "wk-1"

    # Without a name, a new one begins at the default branch as before.
    assert {:ok, path, %{}} = Worktrees.ensure_detailed(here, "wk-2")
    assert head(path) == git!(here, ~w(rev-parse origin/main))

    assert {:error, "Ontic could not make the worktree. There is no branch feat/z on origin" <> _,
            _} =
             Worktrees.ensure_detailed(here, "wk-3", from: "feat/z")

    assert Worktrees.registered(here, "wk-3") == nil
  end

  @tag spec: "ontic.worktrees.start_branch"
  @tag :capture_log
  test "a worktree that is there stays as it is and says what it lacks, and so does a failed fetch",
       %{root: root, here: here, there: there} do
    {:ok, path, %{}} = Worktrees.ensure_detailed(here, "wk-1")
    before = head(path)
    y = pushed!(there, "feat/y")

    assert {:ok, ^path, %{setup_log: said}} =
             Worktrees.ensure_detailed(here, "wk-1", from: "feat/y")

    assert said =~ "lacks commits of feat/y"
    assert head(path) == before

    # The same for a branch whose worktree is gone.
    git!(here, ["branch", "wk-0", "main"])

    assert {:ok, _path, %{setup_log: "This branch was there already" <> _}} =
             Worktrees.ensure_detailed(here, "wk-0", from: "feat/y")

    git!(path, ["merge", "-q", y])
    assert {:ok, ^path, meta} = Worktrees.ensure_detailed(here, "wk-1", from: "feat/y")
    assert meta == %{}

    File.rename!(Path.join(root, "origin.git"), Path.join(root, "away.git"))

    assert {:ok, ^path, %{setup_log: "The last git fetch failed" <> _}} =
             Worktrees.ensure_detailed(here, "wk-1", from: "feat/y")

    assert {:ok, _path, %{setup_log: "The last git fetch failed" <> _}} =
             Worktrees.ensure_detailed(here, "wk-2", from: "feat/y")

    assert {:error, "Ontic could not make the worktree. There is no branch feat/z here, and" <> _,
            _} =
             Worktrees.ensure_detailed(here, "wk-3", from: "feat/z")
  end

  @tag spec: "ontic.worktrees.start_branch"
  test "a branch that was merged and deleted on origin does not come back with its old commits",
       %{root: root, here: here, there: there} do
    pushed!(there, "wk-9")
    git!(here, ~w(fetch -q))
    git!(there, ~w(switch -q main))
    new = commit!(there, "newer")
    git!(there, ~w(push -q origin main :wk-9))

    # wt with no linked machine is asked as before, and git after a fetch.
    log = fake_wt!(%{"new" => ~s(echo '[{"path":"#{root}/made","created":true}]')})
    assert {:ok, _, _} = Worktrees.ensure_detailed(here, "wk-9")
    assert git_calls(log) == ["new wk-9 --json"]

    Ontic.TestEnv.put(Worktrees, env: [{"HOME", root}, {"PATH", "/usr/bin:/bin"}])
    assert {:ok, path, %{}} = Worktrees.ensure_detailed(here, "wk-9")
    assert head(path) == new
  end

  @tag spec: "ontic.worktrees.start_branch"
  test "origin is asked also when its default branch is not known here", %{
    root: root,
    there: there
  } do
    y = pushed!(there, "feat/y")
    git!(root, ~w(init -q -b trunk bare))
    bare = Path.join(root, "bare")
    commit!(bare, "one")
    git!(bare, ["remote", "add", "origin", Path.join(root, "origin.git")])
    assert {:ok, path, %{}} = Worktrees.ensure_detailed(bare, "wk-1", from: "feat/y")
    assert head(path) == y
  end

  @tag spec: "ontic.worktrees.start_branch"
  test "wt is told where to begin, and nothing more for a new branch on one machine", %{
    here: here,
    there: there,
    root: root
  } do
    pushed!(there, "feat/x")
    pushed!(there, "feat/y")
    log = fake_wt!(%{"new" => ~s(echo '[{"path":"#{root}/made","created":true}]')})

    assert {:ok, _, _} = Worktrees.ensure_detailed(here, "wk-1")
    refute git!(here, ~w(branch -r)) =~ "feat/x"
    assert {:ok, _, _} = Worktrees.ensure_detailed(here, "wk-2", from: "feat/y")
    # With a linked machine, origin is asked for the branch itself.
    paths = Keyword.put(Ontic.Env.get(Ontic.Paths, []), :config, Path.join(root, "config"))
    Ontic.TestEnv.put(Ontic.Paths, paths)
    peers = Ontic.Instances.peers_path()
    assert String.starts_with?(peers, root)
    File.mkdir_p!(Path.dirname(peers))
    File.write!(peers, ~s([{"name":"annex","ssh_target":"me@annex","allowed_domains":["work"]}]))
    File.chmod!(peers, 0o600)
    assert {:ok, _, _} = Worktrees.ensure_detailed(here, "feat/x")

    assert git_calls(log) == [
             "new wk-1 --json",
             "new wk-2 --from origin/feat/y --json",
             "new feat/x --from origin/feat/x --json"
           ]
  end

  @tag spec: "ontic.workers.pushed_work"
  test "the work in a worktree: its branch and commit, whether origin has it, and what is not committed",
       %{here: here, there: there} do
    Ontic.TestEnv.put(Status, impl: Status)
    pushed!(there, "feat/x")
    {:ok, path, _} = Worktrees.ensure_detailed(here, "feat/x")

    assert %{branch: "feat/x", pushed: true, behind: 0, files: []} = Status.work_in(path)
    refute Worktrees.unpushed?(here, "feat/x")
    refute Worktrees.unpushed?(here, "feat/none")

    commit!(there, "two")
    git!(there, ~w(push -q origin feat/x))
    git!(here, ~w(fetch -q))
    assert %{behind: 1, pushed: true} = Status.work_in(path)
    refute Worktrees.unpushed?(here, "feat/x")

    # Never pushed, but with no commit of its own.
    git!(here, ~w(branch wk-new origin/main))
    refute Worktrees.unpushed?(here, "wk-new")

    sha = commit!(path, "mine")
    File.write!(Path.join(path, "a b.txt"), "x")
    git!(path, ["add", "a b.txt"])
    File.write!(Path.join(path, "new.txt"), "x")

    assert %{commit: ^sha, pushed: false, files: ["a b.txt", "new.txt"]} = Status.work_in(path)
    assert Worktrees.unpushed?(here, "feat/x")
    for n <- 1..250, do: File.write!(Path.join(path, "many-#{n}"), "x")
    assert %{commit: ^sha, files: files} = Status.work_in(path)
    assert length(files) == 252
    assert Status.work_in(nil) == :unknown
    assert Status.work_in(path <> "-gone") == :unknown
  end
end
