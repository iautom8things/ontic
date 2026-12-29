defmodule Ontic.Worktrees.Status do
  @moduledoc """
  What a worktree holds beyond its HEAD: how many paths changed and how far
  its branch is ahead of or behind its upstream (ontic.worktrees.status).
  Only a single project's Worktrees tab asks, once per load, so the
  inventory itself never forks.

  `read/1` is the behaviour's one callback. The real one runs `git status
  --porcelain=v1 --branch` with a 5 second limit, with
  `--no-optional-locks` so it never takes index.lock from under a live
  agent's commit and `core.fsmonitor` off so a repo's config runs no hook
  in Ontic (ontic.git_diff.git_safety), and answers `:unknown`
  when git fails or runs over. Config `config :ontic, Ontic.Worktrees.Status,
  impl: module`; test config puts `Ontic.Worktrees.Status.Stub` there, so no
  test forks git outside an explicit boundary test.
  """

  @type t :: %{
          dirty: non_neg_integer(),
          ahead: non_neg_integer(),
          behind: non_neg_integer(),
          upstream: String.t() | nil
        }

  @type work :: %{
          branch: String.t() | nil,
          commit: String.t(),
          pushed: boolean(),
          behind: non_neg_integer(),
          files: [String.t()]
        }

  @callback read(path :: Path.t()) :: t() | :unknown
  @callback work(path :: Path.t()) :: work() | :unknown

  @behaviour __MODULE__

  @timeout to_timeout(second: 5)
  @max_bytes 1_000_000

  @doc "The status of each worktree in `paths`, read side by side, as a map by path."
  @spec read_all([Path.t()]) :: %{Path.t() => t() | :unknown}
  def read_all(paths) do
    impl = impl()

    paths
    |> Task.async_stream(&{&1, impl.read(&1)},
      timeout: @timeout + to_timeout(second: 5),
      on_timeout: :kill_task,
      max_concurrency: 8,
      zip_input_on_exit: true
    )
    |> Map.new(fn
      {:ok, pair} -> pair
      {:exit, {path, _reason}} -> {path, :unknown}
    end)
  end

  @doc """
  What another machine can get of the worktree at `path` (ontic.workers.pushed_work): its
  branch, its commit, whether a branch on origin has that commit, how many commits of its
  own branch there it lacks, and the files that are not committed. It reads what git knows
  here and asks no remote.
  """
  @spec work_in(Path.t() | nil) :: work() | :unknown
  def work_in(nil), do: :unknown
  def work_in(path), do: impl().work(path)

  @impl __MODULE__
  def work(path) do
    with true <- File.dir?(path),
         {:ok, output} <-
           whole(git(path, ~w(status --porcelain=v2 --branch --untracked-files=normal))),
         %{commit: "" <> commit} = work <- parse_work(output),
         {:ok, on} <-
           git(
             path,
             ~w(for-each-ref --count=1 --contains #{commit} --format=x refs/remotes/origin)
           ) do
      Map.merge(work, %{pushed: String.trim(on) != "", behind: behind(path, work.branch)})
    else
      _unknown -> :unknown
    end
  end

  # Zero as well when the branch is not on origin.
  defp behind(_path, nil), do: 0

  defp behind(path, branch) do
    with {:ok, output} <-
           git(path, ["rev-list", "--count", "HEAD..refs/remotes/origin/" <> branch]),
         {n, _rest} <- Integer.parse(output) do
      n
    else
      _none -> 0
    end
  end

  defp git(path, args) do
    Ontic.Worktrees.run(
      "git " <> hd(args),
      "git",
      ["--no-optional-locks", "-c", "core.fsmonitor=false"] ++ args,
      path,
      @timeout,
      max_bytes: @max_bytes
    )
  end

  # Past the cap the branch, the commit and the files read so far still count.
  defp whole({:error, %{capped: true, stdout: output}}), do: {:ok, output}
  defp whole(result), do: result

  @doc "Reads `git status --porcelain=v2 --branch` output. The commit is nil before the first one."
  @spec parse_work(String.t()) :: %{
          branch: String.t() | nil,
          commit: String.t() | nil,
          files: [String.t()]
        }
  def parse_work(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.reduce(%{branch: nil, commit: nil, files: []}, fn
      "# branch.oid (initial)", work -> work
      "# branch.oid " <> sha, work -> %{work | commit: sha}
      "# branch.head (detached)", work -> work
      "# branch.head " <> name, work -> %{work | branch: name}
      "#" <> _other, work -> work
      line, work -> %{work | files: [changed(line) | work.files]}
    end)
    |> Map.update!(:files, &Enum.reverse/1)
  end

  # The fields before the path, by the kind of entry. A renamed one ends in its old path.
  defp changed(line) do
    fields = %{"1" => 9, "2" => 10, "u" => 11}
    parts = Map.get(fields, String.first(line), 2)

    line
    |> String.split(" ", parts: parts)
    |> List.last()
    |> String.split("\t")
    |> hd()
  end

  @impl __MODULE__
  def read(path) do
    if File.dir?(path) do
      case Ontic.Worktrees.run(
             "git status",
             "git",
             ["--no-optional-locks", "-c", "core.fsmonitor=false"] ++
               ["status", "--porcelain=v1", "--branch"],
             path,
             @timeout
           ) do
        {:ok, output} -> parse(output)
        {:error, _failure} -> :unknown
      end
    else
      :unknown
    end
  end

  @doc """
  Reads `git status --porcelain=v1 --branch` output: the `##` line's
  upstream, ahead and behind, and one changed path per other line.
  """
  @spec parse(String.t()) :: t()
  def parse(output) do
    {head, rest} =
      case String.split(output, "\n", trim: true) do
        ["## " <> head | rest] -> {head, rest}
        rest -> {"", rest}
      end

    upstream =
      case Regex.run(~r/\.\.\.(\S+)/, head) do
        [_, upstream] -> upstream
        nil -> nil
      end

    %{
      dirty: length(rest),
      ahead: count(head, "ahead"),
      behind: count(head, "behind"),
      upstream: upstream
    }
  end

  defp count(head, word) do
    case Regex.run(~r/#{word} (\d+)/, head) do
      [_, n] -> String.to_integer(n)
      nil -> 0
    end
  end

  defp impl, do: Keyword.get(Ontic.Env.get(__MODULE__, []), :impl, __MODULE__)
end
