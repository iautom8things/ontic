defmodule Ontic.PrWatcher.Token do
  @moduledoc """
  Where the PR watcher gets a GitHub token for an account
  (ontic.workers.no_github_poller). `fetch/1` asks the module set as
  `config :ontic, Ontic.PrWatcher, token: <module>`, `Ontic.PrWatcher.Token.Gh`
  by default, which runs `gh auth token --user <account>`. config/test.exs
  sets a stub that runs no command, so no test reaches gh.
  """

  @doc "A token for GitHub `account`, or why there is none."
  @callback fetch(account :: String.t()) :: {:ok, String.t()} | {:error, term()}

  @doc "A token for `account` from the configured source."
  @spec fetch(String.t()) :: {:ok, String.t()} | {:error, term()}
  def fetch(account) when is_binary(account) do
    Ontic.Env.get(Ontic.PrWatcher, [])
    |> Keyword.get(:token, Ontic.PrWatcher.Token.Gh)
    |> apply(:fetch, [account])
  end
end
