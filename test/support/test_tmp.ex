defmodule Ontic.TestTmp do
  @moduledoc """
  Scratch directories inside this run's tmp root (the parent of every
  Ontic.Paths root in test), which test/test_helper.exs removes after the
  suite. Tests never write inside the checkout or the home directory.
  """

  @doc "This run's tmp root."
  def run_root, do: Path.dirname(Ontic.Paths.state_dir())

  @doc """
  Removes the roots of runs that ended without doing so. A run that was killed never
  reaches the end of test/test_helper.exs. The folders are read before the processes, so
  a run that starts meanwhile keeps its own.
  """
  @spec sweep(Path.t()) :: :ok
  def sweep(tmp \\ Path.dirname(run_root())) do
    roots =
      for name <- File.ls!(tmp),
          [_, pid] <- [Regex.run(~r/\Atest-ontic-(\d+)\z/, name)],
          do: {pid, Path.join(tmp, name)}

    with [_ | _] <- roots, {pids, 0} <- System.cmd("ps", ["-A", "-o", "pid="]) do
      alive = String.split(pids)
      for {pid, root} <- roots, pid not in alive, do: remove(root)
    end

    :ok
  end

  @doc """
  Removes the folder `root` and all in it, also from folders a test made read-only, and
  prints one line when something stays. A link goes by itself, never what it points to.
  """
  @spec remove(Path.t()) :: :ok
  def remove(root) do
    with {:error, reason, path} <- delete(root),
         do: IO.puts("#{root} stays: #{path}: #{:file.format_error(reason)}")

    :ok
  end

  defp delete(root) do
    open(root)
    File.rm_rf(root)
  end

  # Only folders: a file may be a hard link to one outside, and needs no mode to be removed.
  defp open(path) do
    with {:ok, %{type: :directory}} <- File.lstat(path) do
      _ = File.chmod(path, 0o700)
      with {:ok, names} <- File.ls(path), do: Enum.each(names, &open(Path.join(path, &1)))
    end
  end

  @doc """
  A fresh, empty directory under the run root. It goes when the test that asked for it ends,
  if that test uses `Ontic.DataCase`, `OnticWeb.ConnCase` or `Ontic.SqliteRepo`, and otherwise
  with the run.
  """
  def dir!(label) do
    dir = Path.join([run_root(), "scratch", "#{label}-#{System.unique_integer([:positive])}"])
    File.mkdir_p!(dir)
    Ontic.TestEnv.own_dir(dir)
    dir
  end

  @doc """
  Gives the test a folder of its own for the root `name` of Ontic.Paths (`:config`, `:logs`),
  empty, so nothing it writes there reaches a test beside or after it.
  """
  @spec own_root!(atom()) :: Path.t()
  def own_root!(name) do
    dir = dir!(to_string(name))
    Ontic.TestEnv.put(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), name, dir))
    dir
  end

  @doc "Removes the directories `dir!/1` gave the test `owner`. What stays goes with the run."
  @spec remove_dirs(pid()) :: :ok
  def remove_dirs(owner), do: owner |> Ontic.TestEnv.take_dirs() |> Enum.each(&delete/1)

  @doc "A scratch file holding `bytes`, as an upload's temp file does."
  def file!(bytes) do
    path = Path.join(dir!("file"), "upload")
    File.write!(path, bytes)
    path
  end

  @doc "A scratch directory without the host's temporary-directory symlinks."
  def physical_dir!(label) do
    {:ok, dir} = Ontic.Ops.Disk.realpath(dir!(label))
    dir
  end

  @doc """
  Every file and folder of the Git checkout `dir` with its mode, times and
  bytes, and the bytes of its index. Equal before and after means untouched.
  """
  def checkout!(dir) do
    {index, 0} = System.cmd("git", ~w(rev-parse --path-format=absolute --git-path index), cd: dir)
    {tree!(dir), File.read(String.trim_trailing(index, "\n"))}
  end

  defp tree!(path) do
    stat = File.lstat!(path)

    below =
      if stat.type == :directory,
        do: for(name <- File.ls!(path), name != ".git", do: {name, tree!(Path.join(path, name))}),
        else: File.read(path)

    {stat.type, stat.mode, stat.inode, stat.mtime, stat.ctime, Enum.sort(List.wrap(below))}
  end

  @doc """
  Makes `path` a git repository with one commit and, unless
  `beadwork: false`, a local beadwork branch: a bw board as
  `Ontic.Bw.board?/1` sees it. Returns `path`.
  """
  def board!(path, opts \\ []) do
    File.mkdir_p!(path)
    git!(path, ["init", "--quiet", "--initial-branch=main"])

    git!(path, [
      "commit",
      "--quiet",
      "--allow-empty",
      "--message",
      Keyword.get(opts, :root_message, "init")
    ])

    if Keyword.get(opts, :beadwork, true), do: git!(path, ["branch", "beadwork"])
    path
  end

  # The real git, with an identity and none of a hook's GIT_ variables.
  defp git!(dir, args) do
    env = [
      {"GIT_AUTHOR_NAME", "Ontic test"},
      {"GIT_AUTHOR_EMAIL", "test@ontic.invalid"},
      {"GIT_COMMITTER_NAME", "Ontic test"},
      {"GIT_COMMITTER_EMAIL", "test@ontic.invalid"},
      {"GIT_DIR", nil},
      {"GIT_WORK_TREE", nil},
      {"GIT_INDEX_FILE", nil}
    ]

    {_output, 0} = System.cmd("git", ["-C", dir | args], env: env, stderr_to_stdout: true)
    :ok
  end
end
