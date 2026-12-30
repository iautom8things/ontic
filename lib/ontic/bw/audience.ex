defmodule Ontic.Bw.Audience do
  @moduledoc """
  Who can read a board. A board travels with its repo, so a public repo shows every comment to
  everybody, and a company's private one shows it to the owner's colleagues.
  """
  alias Ontic.Bw.Boards
  alias Ontic.GithubAccounts
  alias Ontic.PrWatcher.{GitHub, Token}
  alias Ontic.Repos.GitMeta

  @type t :: :owner | :colleagues | :anyone

  @doc """
  `:owner` for a board whose repo has no remote, or only private ones of the owner's own GitHub
  account. `:colleagues` when each remote is private and one belongs to somebody else. Everything
  else is `:anyone`, also when GitHub does not answer.
  """
  @spec of(Path.t()) :: t()
  def of(board) do
    with {:ok, common} <- Boards.git_common_dir(board),
         {:ok, keys} <- GitMeta.remote_keys(common) do
      login = GithubAccounts.get(Boards.domain(board))
      readers = Enum.map(keys, &readers(&1, login))
      Enum.find([:anyone, :colleagues], :owner, &(&1 in readers))
    else
      _unknown -> :anyone
    end
  end

  defp readers("github.com/" <> slug, login) when is_binary(login) do
    with [owner, _name] <- String.split(slug, "/"),
         {:ok, token} <- Token.fetch(login),
         {:ok, true} <- GitHub.private?(slug, token) do
      if String.downcase(owner) == String.downcase(login), do: :owner, else: :colleagues
    else
      _unknown -> :anyone
    end
  end

  defp readers(_elsewhere, _login), do: :anyone
end
