defmodule Ontic.GithubAccounts do
  @moduledoc """
  The GitHub account that reads each domain's repos
  (ontic.platform.github_accounts). The name the owner saved on /instances, in
  `github_work_account` or `github_personal_account` in the config directory,
  wins over the one this machine was set up with (`config :ontic,
  :github_accounts`). The file is read on every use, so a change needs no
  restart.

  Only the name is kept. The token stays with gh, and signing in to an account
  is the owner's own step.
  """

  alias Ontic.{HostFiles, Instances}
  alias Ontic.PrWatcher.Token

  # gh takes the name as an argument, so it never starts with a dash.
  @login ~r/\A[A-Za-z0-9][A-Za-z0-9_-]{0,99}\z/

  @type domain :: :work | :personal

  @doc "The account that reads `domain`'s repos, or nil when there is none."
  @spec get(domain()) :: String.t() | nil
  def get(domain), do: saved(domain) || configured(domain)

  @doc "The account the owner saved for `domain`, or nil."
  @spec saved(domain()) :: String.t() | nil
  def saved(domain) do
    with true <- domain in Instances.local_domains(),
         {:ok, body} <- File.read(path(domain)),
         login when login != "" <- String.trim(body) do
      login
    else
      _none -> nil
    end
  end

  @doc "The account this machine was set up with for `domain`, or nil."
  @spec configured(domain()) :: String.t() | nil
  def configured(domain) do
    case Ontic.Env.get(:github_accounts, %{}) do
      %{^domain => login} when is_binary(login) and login != "" -> login
      _none -> nil
    end
  end

  @doc """
  Saves `logins`, one text per domain. A blank one goes back to the account
  this machine was set up with. Nothing is written when one of them is wrong.
  """
  @spec save(%{domain() => String.t()}) :: :ok | {:error, %{atom() => String.t()}}
  def save(logins) do
    logins = Map.new(logins, fn {domain, login} -> {domain, String.trim(login)} end)

    wrong =
      for {domain, login} <- logins,
          login != "" and not (login =~ @login),
          into: %{},
          do: {domain, "Enter the account's name, such as octocat."}

    if wrong == %{},
      do: Enum.reduce_while(logins, :ok, &write/2),
      else: {:error, wrong}
  end

  @doc "Whether gh on this machine is signed in to `login`."
  @spec signed_in?(String.t()) :: boolean()
  def signed_in?(login), do: match?({:ok, _token}, Token.fetch(login))

  @doc "The file that holds `domain`'s account."
  @spec path(domain()) :: Path.t()
  def path(domain), do: Path.join(Ontic.Paths.config_dir(), "github_#{domain}_account")

  defp write({domain, login}, :ok) do
    result =
      cond do
        login == (saved(domain) || "") -> :ok
        login == "" -> HostFiles.remove(path(domain))
        true -> HostFiles.write(path(domain), [login, "\n"])
      end

    case result do
      :ok -> {:cont, :ok}
      {:error, text} -> {:halt, {:error, %{domain => text}}}
    end
  end
end
