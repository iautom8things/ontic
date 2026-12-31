defmodule Ontic.PrWatcher.Token.Gh do
  @moduledoc """
  Reads `account`'s token from gh's keyring with
  `gh auth token --user <account>`, so the watcher reads a work repo as the
  work account whichever account gh has active. The token stays in memory
  for one request and is never logged. gh can renew a login while it is asked,
  and one that is ended in between can be lost. So it has time, and no second
  gh runs for an account while one does. `fetch/2` takes the executable, so
  a test can point it at one that is not gh.
  """
  @behaviour Ontic.PrWatcher.Token

  @impl Ontic.PrWatcher.Token
  def fetch(account), do: fetch(account, System.find_executable("gh"))

  @doc "A token for `account` from the gh at `gh`, or why there is none."
  @spec fetch(String.t(), String.t() | nil) :: {:ok, String.t()} | {:error, term()}
  def fetch(_account, nil), do: {:error, :no_gh}

  def fetch(account, gh), do: fetch(account, gh, to_timeout(second: 15))

  @doc false
  def fetch(account, gh, timeout) do
    :global.trans({{__MODULE__, account}, self()}, fn -> ask(account, gh, timeout) end, [node()])
  end

  defp ask(account, gh, timeout) do
    case Ontic.Ops.Cmd.run_group(gh, ["auth", "token", "--user", account],
           timeout: timeout,
           separate_stderr?: true
         ) do
      {:ok, {{out, _}, 0}} -> token(String.trim(out))
      {:ok, {_, status}} -> {:error, {:gh_exit, status}}
      {:error, _} = error -> error
    end
  end

  defp token(""), do: {:error, :no_token}
  defp token(token), do: {:ok, token}
end
