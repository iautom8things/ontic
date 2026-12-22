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

  @callback read(path :: Path.t()) :: t() | :unknown

  @behaviour __MODULE__

  @timeout to_timeout(second: 5)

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
