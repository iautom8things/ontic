defmodule Ontic.TestTmp do
  @moduledoc """
  Scratch directories inside this run's tmp root (the parent of every
  Ontic.Paths root in test), which test/test_helper.exs removes after the
  suite. Tests never write inside the checkout or the home directory.
  """

  @doc "This run's tmp root."
  def run_root, do: Path.dirname(Ontic.Paths.state_dir())

  @doc "A fresh, empty directory under the run root."
  def dir!(label) do
    dir = Path.join([run_root(), "scratch", "#{label}-#{System.unique_integer([:positive])}"])
    File.mkdir_p!(dir)
    dir
  end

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
