defmodule Ontic.Workers.PlacementTest do
  use Ontic.RuntimeCase, async: true
  @moduletag :workers

  alias Ontic.{Repo, TestTmp}
  alias Ontic.Workers.{Apply, Placement, Preflight, TruthCheck}

  @nfd "cafe\u0301"

  # tracked: files in the index. change: what the patch does, nil to delete.
  # setup: runs once the tracked files are on disk.
  @shapes [
    {"an edit, a nested file and a new mode",
     tracked: %{"k" => "a\n", "run" => "x\n", "other" => "o\n"},
     change: %{"k" => "b\n", "n/m/x" => "new\n", "run" => {"x\n", "100755"}}},
    {"a folder to a file",
     tracked: %{"d/x" => "x\n", "d/e/y" => "y\n", "p/d/x" => "x\n"},
     change: %{"d/x" => nil, "d/e/y" => nil, "d" => "d\n", "p/d/x" => nil, "p/d" => "x\n"},
     setup: :empty_folder_in_d},
    {"a file to a folder", tracked: %{"f" => "f\n"}, change: %{"f" => nil, "f/in/x" => "f\n"}},
    {"a file renamed by case",
     tracked: %{"foo" => "f\n"}, change: %{"foo" => nil, "Foo" => "f\n"}},
    {"a folder renamed by case",
     tracked: %{"foo/x" => "x\n", "foo/y" => "y\n"},
     change: %{"foo/x" => nil, "foo/y" => nil, "Foo/x" => "x\n", "Foo/y" => "y\n"}},
    {"a folder renamed by case that holds an ignored file",
     tracked: %{"foo/x" => "x\n"}, change: %{"foo/x" => nil, "Foo/x" => "x\n"}, setup: :ignored},
    {"deletes that empty some folders",
     tracked: %{
       "a/b/x" => "x\n",
       "a/c/y" => "y\n",
       "foo/x" => "x\n",
       "m/x" => "x\n",
       "m/y" => "y\n"
     },
     change: %{"a/b/x" => nil, "a/c/y" => nil, "foo/x" => nil, "m/x" => nil, "m/y" => "z\n"},
     setup: :ignored},
    {"an empty folder in the way",
     tracked: %{"k" => "k\n"}, change: %{"n" => "n\n"}, setup: :empty_folders},
    {"a decomposed name",
     tracked: %{@nfd => "a\n", "k" => "a\n"}, change: %{@nfd => "b\n", "k" => "b\n"}},
    {"odd names",
     tracked: %{"-n" => "a\n", "two\nlines" => "a\n", " s p " => "a\n", "~t" => "a\n"},
     change: %{
       "-n" => "b\n",
       "two\nlines" => nil,
       " s p " => "b\n",
       "~t" => "b\n",
       "-d/\n" => "c\n"
     }},
    {"local line endings and a private mode",
     tracked: %{"w" => "a\nb\n", "secret" => "a\n"},
     change: %{"w" => "a\nc\n", "secret" => "b\n"},
     setup: :local_bytes},
    {"attributes changed by the same patch",
     tracked: %{".gitattributes" => "*.b eol=crlf\n", "t.a" => "1\n", "t.b" => "1\n"},
     change: %{".gitattributes" => "*.a text eol=crlf\n", "t.a" => "2\n", "t.b" => "2\n"}},
    {"attributes Git does not track",
     tracked: %{"s/t" => "1\n"}, change: %{"s/t" => "2\n"}, setup: :local_attributes},
    {"filters that need the checkout",
     tracked: %{"t" => "a\n", "k" => "a\n"},
     change: %{"t" => "b\n", "k" => "b\n"},
     setup: :filters},
    {"a sparse checkout",
     tracked: %{"h" => "a\n", "k" => "a\n", "out/g" => "g\n"},
     change: %{"h" => "b\n", "k" => "b\n", "out/g" => nil, "out/new" => "n\n", "in/new" => "n\n"},
     setup: :sparse},
    {"a left-out file that Git was told to expect on disk",
     tracked: %{"h" => "a\n", "k" => "a\n"},
     change: %{"h" => "b\n", "k" => "b\n"},
     setup: :expected},
    {"an edited file outside the sparse patterns",
     tracked: %{@nfd => "a\n", "h" => "a\n", "k" => "a\n"},
     change: %{"k" => "b\n"},
     setup: :outside_edited},
    {"a clean file outside the sparse patterns",
     tracked: %{"h" => "a\n", "k" => "a\n"},
     change: %{"h" => "b\n", "k" => "b\n"},
     setup: :outside_clean},
    {"a skipped file outside sparse mode",
     tracked: %{"h" => "a\n", "k" => "a\n"},
     change: %{"h" => "b\n", "k" => "b\n"},
     setup: :skipped},
    {"a version 4 index",
     tracked: %{"dir/one" => "a\n", "dir/two" => "a\n", "z" => "a\n"},
     change: %{"dir/two" => "b\n", "z" => "b\n"},
     setup: :version_4},
    {"a split index",
     tracked: %{"k" => "a\n", "z" => "a\n"}, change: %{"z" => "b\n"}, setup: :split_index},
    {"a SHA-256 repository", tracked: %{"k" => "a\n"}, change: %{"k" => "b\n"}, format: "sha256"},
    {"a linked worktree",
     tracked: %{"k" => "a\n"}, change: %{"k" => nil, "l" => "b\n"}, linked: true}
  ]

  for {name, shape} <- @shapes do
    @tag shape: shape
    @tag :capture_log
    @tag spec: "ontic.workers.req.truth_checks"
    test "#{name}: refused, taken back and landed", %{seeded: s, shape: shape} do
      dir = checkout(shape)
      patch = patch(shape)
      id = worker(s, dir)
      before = TestTmp.checkout!(dir)

      # Permission is lost once Git has written the files.
      allow(2)
      assert {:error, :uncertified} = Apply.submit(id, patch)
      assert TestTmp.checkout!(dir) == before
      allow(:always)

      lose_index(fn -> assert {:error, :publish_failed} = Apply.submit(id, patch) end)
      assert files(dir) == files(elem(before, 0))

      reference = checkout(shape)
      land_with_git(reference, shape)
      dirty = git(reference, ~w(diff-files --name-only -z))
      assert {:ok, []} = Apply.submit(id, patch)
      assert git(dir, ~w(diff-files --name-only -z)) == dirty
      assert files(dir) == files(reference)
      assert git(dir, ~w(ls-files -s -t -z)) == git(reference, ~w(ls-files -s -t -z))
      assert leftovers(dir) == []
      # A skip mark on a file that is there shows only once the file is gone.
      for path <- ["h", @nfd], at <- [dir, reference], do: File.rm(Path.join(at, path))
      assert git(dir, ~w(ls-files -t -z)) == git(reference, ~w(ls-files -t -z))
    end
  end

  @tag spec: "ontic.workers.req.truth_checks"
  test "a path too long for the private folder is refused", %{seeded: s} do
    {limit, 0} = System.cmd("getconf", ["PATH_MAX", "/"])
    root = TestTmp.physical_dir!("placement")
    # The checkout has a numbered name of its own, so leave a few bytes for it.
    room = String.to_integer(String.trim(limit)) - byte_size(root) - 40
    folder = Enum.map_join(1..div(room, 50), "/", fn _ -> String.duplicate("d", 49) end)

    for {tracked, change} <- [
          {%{"k" => "a\n", (folder <> "/x") => "a\n"},
           %{"k" => "b\n", (folder <> "/x") => "b\n"}},
          {%{"k" => "a\n"}, %{"k" => "b\n", (folder <> "/x") => "b\n"}}
        ] do
      shape = [tracked: tracked, change: change]
      dir = checkout(shape)
      before = TestTmp.checkout!(dir)
      assert {:error, {:refused, why}} = Apply.submit(worker(s, dir), patch(shape))
      assert why =~ "too long"
      assert TestTmp.checkout!(dir) == before
      assert leftovers(dir) == []
    end
  end

  @tag spec: "ontic.workers.req.truth_checks"
  test "a new name that is a tracked file under another spelling is refused as such", %{seeded: s} do
    for {tracked, added} <- [{"foo", "Foo"}, {"foo", "Foo/x"}, {"foo/x", "Foo"}] do
      shape = [tracked: %{tracked => "a\n"}, change: %{added => "b\n"}]
      dir = checkout(shape)
      before = TestTmp.checkout!(dir)
      one_file? = File.exists?(Path.join(dir, "FOO"))
      result = Apply.submit(worker(s, dir), patch(shape))

      if one_file? do
        assert {:error, {:refused, "Two names" <> _}} = result
        assert TestTmp.checkout!(dir) == before
      else
        assert {:ok, []} = result
      end
    end
  end

  @tag spec: "ontic.workers.req.truth_checks"
  test "a file Git ignores is never replaced", %{seeded: s} do
    for {shape, kept} <- [
          {[tracked: %{"k" => "k\n"}, change: %{"foo/keep" => "new\n"}, setup: :ignored],
           "foo/keep"},
          {[
             tracked: %{"foo/x" => "x\n"},
             change: %{"foo/x" => nil, "foo" => "f\n"},
             setup: :ignored
           ], "foo/keep"},
          {[tracked: %{"k" => "k\n"}, change: %{"foo" => "f\n"}, setup: :ignored], "foo/keep"},
          {[tracked: %{"k" => "k\n"}, change: %{"foo/keep/x" => "f\n"}, setup: :ignored],
           "foo/keep"}
        ] do
      dir = checkout(shape)
      before = TestTmp.checkout!(dir)
      assert {:error, {:refused, why}} = Apply.submit(worker(s, dir), patch(shape))
      assert why =~ "does not track"
      assert TestTmp.checkout!(dir) == before
      assert File.read!(Path.join(dir, kept)) == "local\n"
    end
  end

  @tag spec: "ontic.workers.req.truth_checks"
  test "a sparse checkout that does not match its patterns is refused", %{seeded: s} do
    shape = [
      tracked: %{"h" => "a\n", "k" => "a\n"},
      change: %{"k" => "b\n"},
      setup: :sparse
    ]

    dir = checkout(shape)
    File.write!(Path.join(dir, ".git/info/sparse-checkout"), "/*\n!/k\n")
    before = TestTmp.checkout!(dir)
    assert {:error, {:refused, why}} = Apply.submit(worker(s, dir), patch(shape))
    assert why =~ "sparse-checkout reapply"
    assert TestTmp.checkout!(dir) == before
  end

  @tag spec: "ontic.workers.req.truth_checks"
  test "two names that are one file on this disk are refused, and any other disk is", %{seeded: s} do
    shape = [tracked: %{"k" => "k\n"}, change: %{"A" => "1\n", "a" => "2\n"}]
    dir = checkout(shape)
    before = TestTmp.checkout!(dir)
    one_file? = File.exists?(Path.join(dir, "K"))
    result = Apply.submit(worker(s, dir), patch(shape))

    if one_file? do
      assert {:error, {:refused, "Two names" <> _}} = result
      assert TestTmp.checkout!(dir) == before
    else
      assert {:ok, []} = result
    end

    identity = %{dir: dir, gitdir: Path.join(dir, ".git"), root: {-1, 0, 0}}
    assert {:error, {:refused, "Ontic found no place" <> _}} = Placement.open(identity)
  end

  @tag spec: "ontic.workers.req.truth_checks"
  @tag :capture_log
  test "an edit made after the check stops the patch and is kept", %{seeded: s} do
    shape = [tracked: %{"j" => "a\n", "k" => "a\n"}, change: %{"j" => "b\n", "k" => "b\n"}]
    dir = checkout(shape)
    id = worker(s, dir)

    at_landing(fn -> File.write!(Path.join(dir, "k"), "my edit\n") end, fn ->
      assert {:error, :publish_failed} = Apply.submit(id, patch(shape))
    end)

    assert File.read!(Path.join(dir, "k")) == "my edit\n"
    assert File.read!(Path.join(dir, "j")) == "a\n"
    assert git(dir, ~w(diff-files --name-only)) == "k\n"
    assert [%{published_at: nil}] = Repo.all(TruthCheck)
  end

  @tag spec: "ontic.workers.req.truth_checks"
  @tag :capture_log
  test "a killed caller leaves nothing behind, and the next patch clears an older run's folder",
       %{
         seeded: s
       } do
    shape = [tracked: %{"k" => "a\n"}, change: %{"k" => "b\n"}, setup: :slow]
    dir = checkout(shape)
    patch = patch(shape)
    id = worker(s, dir)
    before = TestTmp.checkout!(dir)
    {pid, ref} = spawn_monitor_submit(id, patch)
    assert eventually(fn -> File.exists?(Path.join(dir, ".git/writing")) end, 20_000)

    [room] = leftovers(dir)
    assert File.stat!(room).mode |> Bitwise.band(0o777) == 0o700
    prefix = String.slice(room, 0..-37//1)

    [stale, holds, other] = [
      prefix <> "a",
      prefix <> "b",
      Path.join(dir, ".git/.ontic-patch-mine")
    ]

    File.mkdir_p!(Path.join(stale, "new/x"))
    File.mkdir_p!(Path.join(holds, "old"))
    File.write!(Path.join(holds, "old/0"), "an original")
    File.mkdir_p!(other)

    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, :killed}
    File.write!(Path.join(dir, ".git/go"), "")
    assert eventually(fn -> not File.exists?(Path.join(dir, ".git/index.lock")) end, 20_000)
    refute File.exists?(room)
    assert TestTmp.checkout!(dir) == before

    assert {:ok, []} = Apply.submit(id, patch)
    assert Enum.sort(leftovers(dir)) == Enum.sort([holds, other])
    assert File.read!(Path.join(holds, "old/0")) == "an original"
  end

  defp spawn_monitor_submit(id, patch) do
    callers = [self() | Process.get(:"$callers", [])]

    spawn_monitor(fn ->
      Process.put(:"$callers", callers)
      Apply.submit(id, patch)
    end)
  end

  defp worker(s, dir) do
    allow(:always)

    Ontic.ToolsHelpers.session!(s.worker, %{
      kind: :worker,
      project_id: s.triage.id,
      mode: :ask,
      worktree: dir,
      ticket_ref: "test"
    }).id
  end

  defp allow(:always), do: put_env(Preflight, mode: :enforce, certify: fn _ -> :read_only end)

  defp allow(times) do
    left = :counters.new(1, [])

    put_env(Preflight,
      mode: :enforce,
      certify: fn _ ->
        :counters.add(left, 1, 1)
        if :counters.get(left, 1) <= times, do: :read_only
      end
    )
  end

  defp lose_index(fun) do
    [dir] = [Repo.one!(from s in Ontic.Sessions.Session, where: s.ticket_ref == "test").worktree]
    index = String.trim_trailing(git(dir, ~w(rev-parse --absolute-git-dir)), "\n") <> "/index.*-*"
    at_landing(fn -> index |> Path.wildcard() |> Enum.each(&File.rm!/1) end, fun)
  end

  # Runs `work` once the receipt is saved, before any file moves.
  defp at_landing(work, fun) do
    name = "landing-#{System.unique_integer([:positive])}"
    :telemetry.attach(name, [:ontic, :repo, :query], &__MODULE__.landing/4, {self(), work})
    fun.()
  after
    for %{id: "landing-" <> _ = id, config: {pid, _}} <- :telemetry.list_handlers([]),
        pid == self(),
        do: :telemetry.detach(id)
  end

  def landing(_event, _measurements, %{query: "INSERT INTO \"truth_checks\"" <> _}, {test, work}) do
    if test == self(), do: work.()
  end

  def landing(_event, _measurements, _meta, _config), do: :ok

  defp leftovers(dir) do
    git = String.trim_trailing(git(dir, ~w(rev-parse --absolute-git-dir)), "\n")
    for name <- File.ls!(git), name =~ ".ontic-patch-", do: Path.join(git, name)
  end

  # Names, types, modes and bytes, without the times and inodes.
  defp files(dir) when is_binary(dir), do: dir |> TestTmp.checkout!() |> elem(0) |> files()

  defp files({type, mode, _inode, _mtime, _ctime, below}) do
    {type, mode,
     for(
       entry <- below,
       do: if(type == :directory, do: {elem(entry, 0), files(elem(entry, 1))}, else: entry)
     )}
  end

  defp checkout(shape) do
    dir = TestTmp.physical_dir!("placement")
    git(dir, ["init", "-q", "--object-format=#{shape[:format] || "sha1"}"])

    dir =
      if shape[:linked] do
        env =
          for key <- ~w(AUTHOR COMMITTER),
              {k, v} <- [NAME: "t", EMAIL: "t@ontic.invalid"],
              do: {"GIT_#{key}_#{k}", v}

        {_, 0} = System.cmd("git", ~w(commit -q --allow-empty -m x), cd: dir, env: env)
        linked = Path.join(TestTmp.physical_dir!("linked"), "tree")
        git(dir, ["worktree", "add", "-q", "--detach", linked])
        linked
      else
        dir
      end

    index(dir, shape[:tracked], [])
    git(dir, ~w(checkout-index -q -a -f -u))
    arrange(shape[:setup], dir)
    dir
  end

  defp index(dir, files, env) do
    lines =
      for {path, value} <- files do
        case value do
          nil -> "0 #{String.duplicate("0", 40)}\t#{path}\0"
          {text, mode} -> "#{mode} #{blob(dir, text)}\t#{path}\0"
          text -> "100644 #{blob(dir, text)}\t#{path}\0"
        end
      end

    list = Path.join(TestTmp.dir!("index"), "list")
    File.write!(list, Enum.sort_by(lines, &(not String.starts_with?(&1, "0 "))))
    script = "git update-index -z --index-info < '#{list}'"
    {_, 0} = System.cmd("sh", ["-c", script], cd: dir, env: env)
  end

  defp blob(dir, text),
    do: dir |> git(["hash-object", "-w", "--no-filters", TestTmp.file!(text)]) |> String.trim()

  # The patch as Git prints it, from a repository of its own.
  defp patch(shape) do
    dir = checkout(shape |> Keyword.take([:tracked]))
    {base, tree} = trees(dir, shape)
    git(dir, ["diff-tree", "-p", "--binary", "--full-index", "--no-renames", base, tree])
  end

  defp land_with_git(dir, shape) do
    {base, tree} = trees(dir, shape)
    git(dir, ["read-tree", "-u", "-m", base, tree])
  end

  defp trees(dir, shape) do
    base = String.trim(git(dir, ~w(write-tree)))
    env = [{"GIT_INDEX_FILE", Path.join(TestTmp.dir!("tree"), "index")}]
    {_, 0} = System.cmd("git", ["read-tree", base], cd: dir, env: env)
    index(dir, shape[:change], env)
    {tree, 0} = System.cmd("git", ["write-tree"], cd: dir, env: env)
    {base, String.trim(tree)}
  end

  defp arrange(nil, _dir), do: :ok
  defp arrange(:empty_folder_in_d, dir), do: File.mkdir_p!(Path.join(dir, "d/empty/er"))
  defp arrange(:empty_folders, dir), do: File.mkdir_p!(Path.join(dir, "n/o"))

  defp arrange(:ignored, dir) do
    ignore(dir, "keep")
    File.mkdir_p!(Path.join(dir, "foo"))
    File.write!(Path.join(dir, "foo/keep"), "local\n")
  end

  defp arrange(:local_bytes, dir) do
    git(dir, ~w(config core.autocrlf input))
    File.write!(Path.join(dir, "w"), "a\r\nb\r\n")
    File.chmod!(Path.join(dir, "secret"), 0o600)
    git(dir, ~w(add w secret))
  end

  defp arrange(:local_attributes, dir) do
    ignore(dir, ".gitattributes")
    File.write!(Path.join(dir, "s/.gitattributes"), "t text eol=crlf\n")
  end

  defp arrange(:filters, dir) do
    File.write!(Path.join(dir, ".git/info/attributes"), "t filter=up\n")
    File.write!(Path.join(dir, ".git/shared"), "k text eol=crlf\n")
    File.write!(Path.join(dir, ".git/up.sh"), "echo \"$1 ${GIT_WORK_TREE-none}\"; cat\n")
    git(dir, ~w(config core.attributesFile .git/shared))
    git(dir, ["config", "filter.up.smudge", "sh .git/up.sh %f"])
    # Cleaning gives other text, so only the index's file times keep it clean.
    git(dir, ~w(config filter.up.clean cat))
  end

  defp arrange(:sparse, dir) do
    git(dir, ~w(config core.sparseCheckout true))
    File.mkdir_p!(Path.join(dir, ".git/info"))
    File.write!(Path.join(dir, ".git/info/sparse-checkout"), "/*\n!/h\n!/out/\n")
    git(dir, ~w(read-tree -m -u) ++ [String.trim(git(dir, ~w(write-tree)))])
    refute File.exists?(Path.join(dir, "h"))
  end

  defp arrange(:expected, dir) do
    arrange(:sparse, dir)
    git(dir, ~w(config sparse.expectFilesOutsideOfPatterns true))
    File.write!(Path.join(dir, "h"), "mine\n")
  end

  defp arrange(:outside_edited, dir) do
    File.mkdir_p!(Path.join(dir, ".git/info"))
    File.write!(Path.join(dir, ".git/info/sparse-checkout"), "/*\n!/h\n!/cafe*\n")
    git(dir, ~w(config core.sparseCheckout true))
    for path <- ["h", @nfd], do: File.write!(Path.join(dir, path), "my own\n")
  end

  defp arrange(:outside_clean, dir) do
    File.mkdir_p!(Path.join(dir, ".git/info"))
    File.write!(Path.join(dir, ".git/info/sparse-checkout"), "/*\n!/h\n")
    git(dir, ~w(config core.sparseCheckout true))
  end

  defp arrange(:skipped, dir) do
    git(dir, ~w(update-index --skip-worktree h))
    File.rm!(Path.join(dir, "h"))
  end

  defp arrange(:version_4, dir), do: git(dir, ~w(update-index --index-version 4))

  defp arrange(:split_index, dir) do
    git(dir, ~w(update-index --split-index))
  end

  defp arrange(:slow, dir) do
    git = Path.join(dir, ".git")
    File.write!(Path.join(git, "info/attributes"), "* filter=slow\n")

    script = """
    if mkdir "#{git}/writing" 2>/dev/null; then
      while [ ! -e "#{git}/go" ]; do sleep 0.02; done
    fi
    cat
    """

    File.write!(Path.join(git, "slow.sh"), script)
    git(dir, ["config", "filter.slow.smudge", "sh '#{git}/slow.sh'"])
  end

  defp ignore(dir, name) do
    File.mkdir_p!(Path.join(dir, ".git/info"))
    File.write!(Path.join(dir, ".git/info/exclude"), name <> "\n")
  end

  defp git(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir)
    out
  end
end
