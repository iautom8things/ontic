defmodule OnticWeb.LinkedGithub do
  @moduledoc """
  The GitHub accounts of a machine and the sign-in to one, for the owner's page there and on a
  linked machine (ontic.platform.github_accounts, ontic.platform.sign_ins). Both ask with `ask/2`,
  so both show the same steps.

  Account names, a link and a one-time code cross the link. A token never does: it stays with gh.
  """
  require Logger

  alias Ontic.{Domains, GithubAccounts, Instances, Paths, SignIns}
  alias OnticWeb.LinkedAsk

  @path "/peer/v1/operator/settings/github"
  @domains [:work, :personal]
  @stale "That changed since. Look at it again."

  @type account :: %{
          domain: Domains.domain(),
          saved: String.t() | nil,
          configured: String.t() | nil,
          login: String.t() | nil
        }
  @type t :: %{accounts: [account()], sign_in: map() | nil}

  ## The machine that answers

  @doc "The accounts of this machine and the sign-in to GitHub that runs, for one domain or both."
  @spec answer(Domains.domain() | nil) :: map()
  def answer(only) do
    accounts =
      for domain <- domains(only) do
        %{
          "domain" => to_string(domain),
          "saved" => GithubAccounts.saved(domain),
          "configured" => GithubAccounts.configured(domain),
          "login" => GithubAccounts.get(domain)
        }
      end

    %{"accounts" => accounts, "sign_in" => sign_in(SignIns.current())}
  end

  defp domains(nil), do: Instances.local_domains()
  defp domains(only), do: Enum.filter(Instances.local_domains(), &(&1 == only))

  defp sign_in(%{program: :github} = now) do
    %{
      "id" => now.id,
      "state" => to_string(now.state),
      "url" => now.url,
      "code" => now.code,
      "why" => now.why,
      "ends_at" => DateTime.to_iso8601(now.ends_at)
    }
  end

  defp sign_in(_other), do: nil

  @doc "One tap of the owner over a link with `only` one domain, or with nil on both."
  @spec run(map(), Domains.domain() | nil) :: {:ok, map()} | {:error, %{atom() => String.t()}}
  def run(%{"set" => "look"}, only), do: {:ok, answer(only)}

  # Asks gh, which can take seconds.
  def run(%{"set" => "check"}, only) do
    logins = only |> domains() |> Enum.map(&GithubAccounts.get/1) |> Enum.uniq()

    signed_in =
      for "" <> _ = login <- logins, into: %{}, do: {login, GithubAccounts.signed_in?(login)}

    {:ok, %{"signed_in" => signed_in}}
  end

  def run(%{"set" => "save", "accounts" => %{} = accounts, "was" => %{} = was}, only) do
    typed =
      for domain <- domains(only),
          text = accounts[to_string(domain)],
          is_binary(text),
          do: {domain, text}

    if Enum.all?(typed, fn {domain, _} ->
         GithubAccounts.saved(domain) == was[to_string(domain)]
       end) do
      with :ok <- GithubAccounts.save(Map.new(typed)), do: {:ok, answer(only)}
    else
      {:error, %{base: @stale}}
    end
  end

  def run(%{"set" => "sign_in"}, only) do
    case SignIns.start(:github) do
      {:ok, _started} -> {:ok, answer(only)}
      {:error, why} -> {:error, %{base: why}}
    end
  end

  def run(%{"set" => "cancel", "id" => id}, only) when is_binary(id) do
    :ok = SignIns.cancel(id)
    {:ok, answer(only)}
  end

  def run(_params, _only), do: {:error, %{base: "It could not do that. Try again."}}

  ## The machine that asks

  @doc "Sends one tap to `machine`, once, or does it here for nil."
  @spec ask(String.t() | nil, map()) ::
          {:ok, t()} | {:ok, %{String.t() => boolean()}} | {:error, %{atom() => String.t()}}
  def ask(nil, params) do
    with {:ok, answer} <- run(params, nil), do: read(answer, "This machine")
  end

  def ask(machine, params) do
    case LinkedAsk.post(machine, @path, params, wait: :long) do
      {:ok, %{"errors" => %{} = errors}} ->
        {:error,
         for(
           field <- [:base | @domains],
           "" <> _ = why <- [errors[to_string(field)]],
           into: %{},
           do: {field, Paths.names_only(why)}
         )}

      {:ok, answer} ->
        read(answer, machine)

      {:error, why} ->
        {:error, %{base: LinkedAsk.undone(machine, why)}}
    end
  end

  defp read(%{"signed_in" => %{} = signed_in}, _machine),
    do: {:ok, for({login, on?} when is_boolean(on?) <- signed_in, into: %{}, do: {login, on?})}

  defp read(answer, machine) do
    case parsed(answer) do
      nil -> {:error, %{base: "#{machine} runs another version of Ontic. Update both."}}
      github -> {:ok, github}
    end
  end

  @doc "What another machine told, or nil from an older Ontic."
  @spec parsed(term()) :: t() | nil
  def parsed(%{"accounts" => accounts} = answer) when is_list(accounts) do
    %{
      accounts:
        for(
          %{"domain" => name} = account <- accounts,
          domain = Enum.find(@domains, &(to_string(&1) == name)),
          do: %{
            domain: domain,
            saved: word(account["saved"]),
            configured: word(account["configured"]),
            login: word(account["login"])
          }
        ),
      sign_in: parsed_sign_in(answer["sign_in"])
    }
  end

  def parsed(_older), do: nil

  # The link is checked on this side too, since the owner opens it here.
  defp parsed_sign_in(%{"id" => "" <> _ = id, "state" => state} = now) do
    sign_in = %{
      id: id,
      state: Enum.find([:starting, :open, :done], :failed, &(to_string(&1) == state)),
      url: now["url"],
      code: word(now["code"]),
      why: word(now["why"]),
      ends_at: time(now["ends_at"])
    }

    if sign_in.state != :open or SignIns.link?(:github, sign_in.url),
      do: sign_in,
      else: %{
        sign_in
        | state: :failed,
          url: nil,
          code: nil,
          why: "Ontic could not read the link."
      }
  end

  defp parsed_sign_in(_none), do: nil

  defp word(word), do: if(is_binary(word) and word != "", do: word)

  defp time("" <> _ = text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _unreadable -> nil
    end
  end

  defp time(_none), do: nil
end
