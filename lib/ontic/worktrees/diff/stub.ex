defmodule Ontic.Worktrees.Diff.Stub do
  @moduledoc """
  The test stand-in for `Ontic.Worktrees.Diff`: it forks nothing and
  answers what `config :ontic, Ontic.Worktrees.Diff, answers: %{root =>
  answer}` holds for the worktree, set with `Ontic.TestEnv.put/2`. An
  answer is a map with `:uncommitted` and `:branch` file lists (each file
  `%{path: path}` plus any of `:old`, `:status`, `:added`, `:deleted`,
  `:hold`), `:patches` (path to diff text or a hold), `:head`, or
  `:error` with the words a failure shows. With `notify: pid` each call
  sends `{:diff_stub, :list | :patch, root}` to that process, so a test
  can prove nothing ran.
  """
  @behaviour Ontic.Worktrees.Diff

  @impl Ontic.Worktrees.Diff
  def list(root, scope, base, _limit) do
    notify(:list, root)

    case answer(root) do
      %{error: words} ->
        {:error, words}

      %{} = answer ->
        {:ok,
         %{
           scope: scope,
           files: answer |> Map.get(scope, []) |> Enum.map(&entry/1),
           more: 0,
           capped?: false,
           head: Map.get(answer, :head, "0123456789abcdef0123456789abcdef01234567"),
           base: base,
           git: []
         }}

      nil ->
        {:error, "Git could not read this worktree."}
    end
  end

  @impl Ontic.Worktrees.Diff
  def patch(root, _listing, entry) do
    notify(:patch, root)

    case root |> answer() |> Kernel.||(%{}) |> Map.get(:patches, %{}) |> Map.get(entry.path) do
      text when is_binary(text) -> {:ok, text}
      hold when is_atom(hold) and hold != nil -> {:error, hold}
      nil -> {:error, "Git could not read this file's diff."}
    end
  end

  defp entry(file) do
    Map.merge(
      %{old: nil, status: :modified, added: nil, deleted: nil, hold: nil},
      Map.take(file, [:path, :old, :status, :added, :deleted, :hold])
    )
  end

  defp answer(root), do: config() |> Keyword.get(:answers, %{}) |> Map.get(root)

  defp notify(call, root) do
    case Keyword.get(config(), :notify) do
      pid when is_pid(pid) -> send(pid, {:diff_stub, call, root})
      _ -> :ok
    end
  end

  defp config, do: Ontic.Env.get(Ontic.Worktrees.Diff, [])
end
