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
  alias Ontic.Ops.Cmd
  alias Ontic.PrWatcher.Token

  # gh takes the name as an argument, so it never starts with a dash.
  @login ~r/\A[A-Za-z0-9][A-Za-z0-9_-]{0,99}\z/

  @gh_ms to_timeout(second: 15)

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

  @doc "The account that the program `gh` uses for a plain command, nil without one, or an error."
  @spec active(Path.t(), [{String.t(), String.t() | false}]) :: {:ok, String.t() | nil} | :error
  def active(gh, env) do
    case Cmd.run_group(gh, ~w(config get user --host github.com), timeout: @gh_ms, env: env) do
      {:ok, {login, 0}} -> {:ok, if(String.trim(login) =~ @login, do: String.trim(login))}
      {:ok, {_no_such_key, status}} when is_integer(status) -> {:ok, nil}
      _failed -> :error
    end
  end

  @doc """
  Makes `before` the account of plain commands again after a sign-in, which gives that place to the
  new one. Agents of both domains run gh, and would go on under another name. Nil leaves the new one.
  Answers what to tell the owner when it did not work.
  """
  @spec put_back(Path.t(), [{String.t(), String.t() | false}], String.t() | nil) ::
          :ok | {:error, String.t()}
  def put_back(_gh, _env, nil), do: :ok

  def put_back(gh, env, before) do
    args = ["auth", "switch", "--hostname", "github.com", "--user", before]

    with {:ok, now} when now != before <- active(gh, env),
         {:ok, {_text, 0}} <- Cmd.run_group(gh, args, timeout: @gh_ms, env: env) do
      :ok
    else
      {:ok, ^before} -> :ok
      _failed -> {:error, not_back(active(gh, env), before)}
    end
  end

  defp not_back({:ok, "" <> _ = now}, before) when now != before,
    do:
      "gh now uses #{now} for agents that run it. Ontic could not switch it back to #{before}. " <>
        "Run gh auth switch --user #{before} in its terminal."

  defp not_back(_unknown, before),
    do:
      "Ontic could not see that gh uses #{before} again for agents that run it. " <>
        "Run gh auth switch --user #{before} in its terminal."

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
