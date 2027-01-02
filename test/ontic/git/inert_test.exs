defmodule Ontic.Git.InertTest do
  # Real git in temp repos whose own config names programs (ontic.git_diff.git_safety).
  use ExUnit.Case, async: true

  @moduletag :ops
  @moduletag timeout: 120_000
  @moduletag spec: "ontic.git_diff.git_safety"

  alias Ontic.Git.Inert
  alias Ontic.Threads.Place
  alias Ontic.Worktrees
  alias Ontic.Worktrees.Status

  setup do
    Ontic.TestEnv.mark_async()
    {root, 0} = System.cmd("pwd", ["-P"], cd: Ontic.TestTmp.dir!("inert"))
    root = String.trim(root)
    env = [{"HOME", root}, {"GIT_CONFIG_NOSYSTEM", "1"}, {"PATH", System.get_env("PATH")}]
    Ontic.TestEnv.put(Worktrees, env: env)
    {:ok, root: root, env: env}
  end

  defp git!(dir, env, args) do
    who = ~w(-c user.name=Jo -c user.email=jo@example.com -c protocol.file.allow=always)
    {out, 0} = System.cmd("git", who ++ args, cd: dir, env: env, stderr_to_stdout: true)
    out
  end

  defp repo!(ctx, name) do
    repo = Path.join(ctx.root, name)
    File.mkdir_p!(repo)
    git!(repo, ctx.env, ~w(init -q -b main))
    File.write!(Path.join(repo, "a.txt"), "one\n")
    git!(repo, ctx.env, ~w(add -A))
    git!(repo, ctx.env, ~w(commit -q -m one))
    repo
  end

  # Every program that a read could run leaves a mark.
  defp trap!(ctx, repo) do
    mark = Path.join(ctx.root, "ran")
    script = Path.join(ctx.root, "trap.sh")
    File.write!(script, "#!/bin/sh\ntouch #{mark}\nexit 1\n")
    File.chmod!(script, 0o755)

    for key <- ~w(core.fsmonitor filter.evil.clean filter.evil.process merge.evil.driver),
        do: git!(repo, ctx.env, ["config", key, script])

    git!(repo, ctx.env, ~w(config filter.evil.required true))
    File.write!(Path.join(repo, ".gitattributes"), "*.txt filter=evil merge=evil\n")
    # As long as before, so git has to read it.
    File.write!(Path.join(repo, "a.txt"), "two\n")
    mark
  end

  test "a status runs no program of the repo and still sees the change", ctx do
    repo = repo!(ctx, "app")
    mark = trap!(ctx, repo)

    assert %{dirty: 2} = Status.read(repo)
    assert %{files: files} = Status.work(repo)
    assert Enum.sort(files) == [".gitattributes", "a.txt"]
    assert Place.left_behind(repo) == 2
    refute File.exists?(mark)

    # The trap works.
    System.cmd("git", ~w(status), cd: repo, env: ctx.env, stderr_to_stdout: true)
    assert File.exists?(mark)
  end

  test "nor one of a submodule, whose change still counts", ctx do
    repo!(ctx, "part")
    repo = repo!(ctx, "app")
    git!(repo, ctx.env, ["submodule", "--quiet", "add", Path.join(ctx.root, "part"), "sub"])
    git!(repo, ctx.env, ~w(commit -q -m sub))
    mark = trap!(ctx, Path.join(repo, "sub"))

    assert %{files: ["sub"]} = Status.work(repo)
    refute File.exists?(mark)
  end

  # It leaves a mark beside the repo when it runs, and takes each x out of the text.
  defp filter!(ctx, name) do
    {mark, script} = {Path.join(ctx.root, name <> ".ran"), Path.join(ctx.root, name <> ".sh")}
    File.write!(script, "#!/bin/sh\ntouch #{mark}\ntr -d x\n")
    File.chmod!(script, 0o755)
    {mark, script}
  end

  test "a filter of the user's own config runs, and one that the repo sets does not", ctx do
    repo = repo!(ctx, "app")
    {users, script} = filter!(ctx, "users")
    {repos, other} = filter!(ctx, "repos")
    git!(repo, ctx.env, ["config", "--global", "filter.lfs.clean", script])
    git!(repo, ctx.env, ~w(config --global filter.lfs.required true))
    File.write!(Path.join(repo, ".gitattributes"), "*.txt filter=lfs\n")
    File.write!(Path.join(repo, "a.txt"), "xxone\n")
    git!(repo, ctx.env, ~w(add -A))
    git!(repo, ctx.env, ~w(commit -q -m attributes))
    # As long as before, and the filter makes of it what was committed.
    File.write!(Path.join(repo, "a.txt"), "xoxne\n")
    File.rm(users)

    assert %{files: []} = Status.work(repo)
    assert File.exists?(users)

    # The repo's own word for it, and a command that Git LFS would run for the repo.
    for key <- ["filter.lfs.clean", "lfs.extension.more.clean"] do
      File.rm(users)
      git!(repo, ctx.env, ["config", key, other])
      assert %{files: ["a.txt"]} = Status.work(repo)
      refute File.exists?(repos) or File.exists?(users)
      git!(repo, ctx.env, ["config", "--unset", key])
    end

    # A worktree's config is the repo's own too.
    git!(repo, ctx.env, ~w(config extensions.worktreeConfig true))
    git!(repo, ctx.env, ["config", "--worktree", "filter.lfs.clean", other])
    assert %{files: ["a.txt"]} = Status.work(repo)
    refute File.exists?(repos) or File.exists?(users)
  end

  test "the user's own filter runs when the repo says the very same, and no other", ctx do
    repo = repo!(ctx, "app")
    {mark, script} = filter!(ctx, "users")
    filter = %{"filter.lfs.clean" => script, "filter.lfs.required" => "true"}

    for {key, value} <- filter,
        where <- ~w(--global --local),
        do: git!(repo, ctx.env, ["config", where, key, value])

    File.write!(Path.join(repo, ".gitattributes"), "*.txt filter=lfs\n")
    File.write!(Path.join(repo, "a.txt"), "xxone\n")
    git!(repo, ctx.env, ~w(add -A))
    git!(repo, ctx.env, ~w(commit -q -m attributes))
    File.write!(Path.join(repo, "a.txt"), "xoxne\n")
    File.rm(mark)
    assert %{files: []} = Status.work(repo)
    assert File.exists?(mark)

    # One character more, and one command that the user's config does not have.
    for {key, value} <- [{"filter.lfs.clean", script <> " "}, {"filter.lfs.process", script}] do
      File.rm(mark)
      git!(repo, ctx.env, ["config", "--local", key, value])
      assert %{files: ["a.txt"]} = Status.work(repo)
      refute File.exists?(mark)
      git!(repo, ctx.env, ["config", "--local", "filter.lfs.clean", script])
    end
  end

  test "a name that cannot be passed on refuses the read", ctx do
    repo = repo!(ctx, "app")
    git!(repo, ctx.env, ["config", "filter.a b.clean", "cat"])
    assert Inert.flags(repo) == {:error, :unnamed}
    assert Status.read(repo) == :unknown
  end
end
