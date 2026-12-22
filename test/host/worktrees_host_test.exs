defmodule Ontic.Host.WorktreesHostTest do
  # Ontic.Worktrees with the real git and make on homebox (make gates-host),
  # in temp repos with no remote. HOME is the tier's tmp HOME, so git reads
  # no user config; each commit names its author on the command line.
  use ExUnit.Case, async: false

  alias Ontic.Worktrees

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

  @tag spec: "ontic.workers.worktree_by_repo_workflow"
  @tag spec: "ontic.workers.scenario.git_fallback_on_host"
  @tag spec: "ontic.workers.scenario.make_module_on_host"
  test "worktrees fall back to git worktree add without the module and use make worktree-new when vendored",
       %{root: root} do
    demo = repo!(root, "demo", %{"README.md" => "demo\n"})
    path = Path.join(root, "demo-ont-12")

    assert Worktrees.ensure(demo, "ont-12") == {:ok, path}
    assert {path, "refs/heads/ont-12"} in worktrees(demo)
    assert Worktrees.registered(demo, "ont-12") == path
    assert Worktrees.ensure(demo, "ont-12") == {:ok, path}
    assert length(worktrees(demo)) == 2

    module = Ontic.TestHost.worktree_mk()

    demo2 =
      repo!(root, "demo2", %{
        "Makefile" => "include make/worktree.mk\n",
        "make/worktree.mk" => File.read!(module),
        "README.md" => "demo2\n"
      })

    assert {:ok, mod_path} = Worktrees.ensure(demo2, "ont-13")
    assert mod_path == Path.join(root, "demo2-ont-13")
    assert {mod_path, "refs/heads/ont-13"} in worktrees(demo2)
  end

  @tag spec: "ontic.workers.failed_setup_cleans_up"
  @tag spec: "ontic.workers.stack_only_when_needed"
  @tag :capture_log
  test "a failed bootstrap goes through the module's own cleanup, and STACK=0 skips the bootstrap",
       %{
         root: root
       } do
    module = Ontic.TestHost.worktree_mk()

    # The host-shell profile's bootstrap syntax-checks every shell script,
    # so one broken script fails it after the worktree exists.
    demo3 =
      repo!(root, "demo3", %{
        "Makefile" => "include make/worktree.mk\n",
        "make/worktree.mk" => File.read!(module),
        "bin/broken.sh" => "#!/bin/bash\nif then\n"
      })

    path = Path.join(root, "demo3-ont-14")

    assert {:error, message} = Worktrees.ensure(demo3, "ont-14")

    # git prints "Preparing worktree" on stderr before the bootstrap runs; the
    # bootstrap's syntax error reaches stdout after it, and the error quotes it.
    assert message =~
             ~r/^Setting up the worktree with the repo's stack failed, so Ontic removed the worktree and its branch\. The setup's last line was “bin\/broken\.sh: line 2: [^”]+”\.$/u

    refute Enum.any?(worktrees(demo3), fn {p, _branch} -> p == path end)
    refute File.exists?(path)

    assert {_, 1} =
             System.cmd("git", ["show-ref", "--verify", "--quiet", "refs/heads/ont-14"],
               cd: demo3
             )

    assert Worktrees.ensure(demo3, "ont-14", stack: false) == {:ok, path}
    assert {path, "refs/heads/ont-14"} in worktrees(demo3)
  end
end
