defmodule Ontic.Worktrees.Status.Stub do
  @moduledoc """
  The test stand-in for `Ontic.Worktrees.Status`: it forks nothing and
  answers what `config :ontic, Ontic.Worktrees.Status, answers: %{path =>
  status}` holds for the path, else `:unknown`. A test sets answers with
  `Ontic.TestEnv.put/2`.
  """
  @behaviour Ontic.Worktrees.Status

  @impl Ontic.Worktrees.Status
  def read(path) do
    Ontic.Env.get(Ontic.Worktrees.Status, [])
    |> Keyword.get(:answers, %{})
    |> Map.get(path, :unknown)
  end

  @impl Ontic.Worktrees.Status
  def work(path) do
    Ontic.Env.get(Ontic.Worktrees.Status, [])
    |> Keyword.get(:works, %{})
    |> Map.get(path, :unknown)
  end
end
