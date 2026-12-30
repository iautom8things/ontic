defmodule Ontic.Repos.GitMetaTest do
  use ExUnit.Case, async: true

  @moduletag :repos

  alias Ontic.Repos.GitMeta

  setup do
    {:ok, root} = Ontic.Ops.Disk.realpath(Ontic.TestTmp.dir!("git-meta"))
    %{root: root}
  end

  @tag spec: "ontic.platform.repo_catalog"
  test "reads hosted identity from origin or the first remote without retaining credentials", %{
    root: root
  } do
    examples = [
      {"git@github.com:Northwind/Cedar.git", "northwind/cedar", "northwind"},
      {"ssh://git@github.com:22/Northwind/Birch.git", "northwind/birch", "northwind"},
      {"https://user:synthetic-pass@github.com/Northwind/Cedar.git/", "northwind/cedar",
       "northwind"},
      {"git@gitlab.example.com:top/Group/Nested/Repo.git", "gitlab.example.com/nested/repo",
       "nested"},
      {"https://git.heroku.com/example-hc-test.git", "git.heroku.com/example-hc-test", nil}
    ]

    for {{url, key, owner}, index} <- Enum.with_index(examples) do
      checkout =
        init(root, "checkout-#{index}", ~s([remote "origin"]\n  url = "#{url}" # remote\n))

      assert {:ok, %{repo_key: ^key, remote_owner: ^owner, last_activity_at: %DateTime{}} = meta} =
               GitMeta.read(checkout)

      refute inspect(meta) =~ "synthetic-pass"
    end

    nested = Path.join(root, "checkout-3/.git")
    assert {:ok, "gitlab.example.com/top/group/nested/repo"} = GitMeta.remote_key(nested)

    for index <- 0..2 do
      assert {:ok, "github.com/northwind/" <> _} =
               GitMeta.remote_key(Path.join(root, "checkout-#{index}/.git"))
    end

    preferred =
      init(root, "preferred", """
      [remote "first"]
        url = git@github.com:first/first.git
      [remote "origin"]
        url = git@github.com:actual/repo.git
      """)

    assert {:ok, %{repo_key: "actual/repo"}} = GitMeta.read(preferred)

    first = init(root, "first", "[remote \"fork\"]\n  url = git@github.com:owner/fork.git\n")
    assert {:ok, %{repo_key: "owner/fork"}} = GitMeta.read(first)
  end

  @tag spec: "ontic.platform.repo_catalog"
  test "a config with a section for each of a thousand branches still names the repo", %{
    root: root
  } do
    branches =
      for n <- 1..1_000,
          do: ~s([branch "fix/a-branch-#{n}"]\n\tremote = origin\n\tmerge = refs/heads/main\n)

    config = [~s([remote "origin"]\n\turl = git@github.com:Northwind/Cedar.git\n) | branches]
    assert IO.iodata_length(config) > 65_536

    assert {:ok, %{repo_key: "northwind/cedar"}} = GitMeta.read(init(root, "busy", config))
  end

  @tag spec: "ontic.platform.repo_catalog"
  test "linked worktrees read shared config and refs but keep their own HEAD", %{root: root} do
    primary = init(root, "primary", ~s([remote "origin"]\nurl = git@github.com:Owner/Repo.git\n))
    git = Path.join(primary, ".git")

    File.write!(
      Path.join(git, "packed-refs"),
      String.duplicate("a", 40) <> " refs/heads/beadwork\n"
    )

    worktree = Path.join(root, "worktree")
    File.mkdir!(worktree)
    dot = Path.join(worktree, ".git")
    linked = Path.join(git, "worktrees/worktree")
    File.mkdir_p!(linked)
    File.write!(dot, "gitdir: #{linked}\n")
    common = Path.join(linked, "commondir")
    File.write!(common, "../..\n")
    assert :ignored = GitMeta.read(worktree)
    File.write!(Path.join(linked, "HEAD"), "ref: refs/heads/worktree\n")
    assert {:ok, %{repo_key: "owner/repo", has_bw_board?: true}} = GitMeta.read(worktree)
    assert :ignored = GitMeta.read(worktree, primary_only: true)
    nested = Path.join(worktree, "subdir")
    File.mkdir!(nested)
    assert {:ok, ^git, "github.com/owner/repo"} = GitMeta.board_origin(nested)

    for bad <- ["", "missing", "../..\nextra", <<0>>, <<255>>] do
      File.write!(common, bad)
      assert :ignored = GitMeta.read(worktree)
    end

    File.write!(dot, "gitdir: ../primary/.git\n")
    assert {:ok, %{repo_key: "owner/repo"}} = GitMeta.read(worktree)
    File.write!(dot, "../primary/.git\n")
    assert :ignored = GitMeta.read(worktree)
  end

  @tag spec: "ontic.platform.repo_catalog"
  test "worktree metadata rejects symlinks and non-directory targets", %{root: root} do
    main = init(root, "main", ~s([remote "origin"]\nurl = git@github.com:Owner/Repo.git\n))
    common = Path.join(main, ".git")
    linked = Path.join(root, "entries/topic")
    File.mkdir_p!(linked)
    File.write!(Path.join(linked, "HEAD"), "ref: refs/heads/topic\n")
    worktree = Path.join(root, "worktree")
    File.mkdir!(worktree)
    dot = Path.join(worktree, ".git")
    pointer = Path.join(linked, "commondir")
    File.write!(dot, "gitdir: #{linked}\n")
    File.write!(pointer, common)
    assert {:ok, %{repo_key: "owner/repo"}} = GitMeta.read(worktree)

    for original <- [
          dot,
          linked,
          Path.join(linked, "HEAD"),
          Path.dirname(linked),
          pointer,
          common,
          main
        ] do
      saved = original <> ".saved"
      File.rename!(original, saved)
      File.ln_s!(saved, original)
      assert :ignored == GitMeta.read(worktree), "followed #{original}"
      assert {:error, :unsafe_git_path} = GitMeta.board_origin(worktree)

      if original in [common, main],
        do: assert({:error, :unsafe_git_path} = GitMeta.remote_key(common))

      File.rm!(original)
      File.rename!(saved, original)
    end

    File.write!(pointer, Path.join(common, "config"))
    assert :ignored = GitMeta.read(worktree)
  end

  defp init(root, name, config) do
    checkout = Path.join(root, name)
    git = Path.join(checkout, ".git")
    File.mkdir_p!(git)
    File.write!(Path.join(git, "config"), config)
    File.write!(Path.join(git, "HEAD"), "ref: refs/heads/main\n")
    checkout
  end
end
