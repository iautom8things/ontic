defmodule Ontic.HostCatalog.Accounts do
  @moduledoc """
  The account each profile on this machine is signed in with
  (ontic.platform.profile_accounts), from its CLI's own answer: `claude auth
  status --json`, Codex's `account/read` and `agy usage --json`. No prompt
  runs and no login file is read. Antigravity names no account.

  Only a CLI that says it has no login makes a profile signed out. One that
  fails, answers late or gets its login from the profile's own variables stays
  unknown and pickable.

  The account is the login, on every machine (ontic.decision.account_is_the_login).
  Its `key` is a digest of the harness, the email and the organization's id, so
  two machines can tell the same account apart from the same profile name. A
  login whose CLI does not say all of them has no key and matches nothing.
  `since` says when a profile was seen to change its account.

  A signed-in answer holds for 30 minutes, or until the profile's login file
  changes, which is looked at by its time alone. A Claude login with no such file
  (macOS keeps it in the keychain) holds for 5 minutes. The rest are asked again at
  every scan, so a new login shows at the next one.
  """

  alias Ontic.Harness.Models.Refresh
  alias Ontic.Ops.Cmd
  alias Ontic.Runtime.{Executables, Profiles}

  @type account :: %{
          required(:signed_in?) => boolean(),
          required(:name) => String.t() | nil,
          required(:at) => DateTime.t(),
          optional(:key) => String.t() | nil,
          optional(:since) => DateTime.t() | nil
        }
  @type accounts :: %{{atom(), String.t()} => account()}

  @timeout to_timeout(second: 10)
  @at_once 4
  @fresh_s 30 * 60
  @no_file_s 5 * 60
  @login_files %{claude: ".credentials.json", codex: "auth.json"}
  @homes %{claude: ".claude", codex: ".codex"}

  @doc "The longest `read/3` takes for `profiles`, in milliseconds."
  def deadline_ms(profiles) do
    count = profiles |> Map.values() |> Enum.map(&length/1) |> Enum.sum()
    ceil(count / @at_once) * @timeout + 1_000
  end

  @doc """
  The accounts of `profiles` (each harness's names). `known` holds the last
  answers, and `ask` answers `{:ok, signed_in?, name, key}` or `:unknown` for one pair.
  """
  @spec read(%{atom() => [String.t()]}, accounts(), ({atom(), String.t()} -> term())) ::
          accounts()
  def read(profiles, known, ask \\ &ask/1) do
    now = DateTime.utc_now()
    pairs = for {harness, names} <- profiles, name <- names, do: {harness, name}

    {kept, asked} =
      Enum.split_with(pairs, &(fresh?(known[&1], now) and unchanged?(&1, known[&1], now)))

    answers =
      asked
      |> Task.async_stream(ask,
        timeout: @timeout,
        on_timeout: :kill_task,
        max_concurrency: @at_once
      )
      |> Enum.zip(asked)

    for {{:ok, {:ok, signed_in?, name, key}}, pair} <- answers,
        into: Map.take(known, kept),
        do: {pair, %{signed_in?: signed_in?, name: name, key: key, at: now}}
  end

  @doc """
  `accounts` with `since`, when each profile's account was seen to differ from
  the one in `before`. Numbers read earlier belong to the account before it.
  """
  @spec since(accounts(), accounts()) :: accounts()
  def since(accounts, before) do
    Map.new(accounts, fn {pair, account} ->
      case before[pair] do
        %{key: old} when is_binary(old) and old != account.key ->
          {pair, Map.put(account, :since, account.at)}

        was ->
          {pair, Map.put(account, :since, was[:since])}
      end
    end)
  end

  @doc """
  Whether the login file of `pair` changed after `account` was read, so the
  answer may be the account before it. Reads the file's time, never the file.
  """
  @spec changed?({atom(), String.t()}, account(), DateTime.t()) :: boolean()
  def changed?(pair, %{at: at}, now \\ DateTime.utc_now()) do
    case login_time(pair) do
      # A time ahead of the clock would ask again forever.
      {:ok, time} -> time >= DateTime.to_unix(at) and time <= DateTime.to_unix(now)
      _none -> false
    end
  end

  defp unchanged?({harness, _name} = pair, account, now) do
    case login_time(pair) do
      {:ok, _time} -> not changed?(pair, account, now)
      :none -> harness != :claude or DateTime.diff(now, account.at) < @no_file_s
      :unwatched -> true
    end
  end

  defp login_time({harness, name}) do
    with %{^harness => file} <- @login_files,
         {:ok, profile} <- Profiles.fetch(harness, name) do
      home = profile.home || Path.join(Ontic.Paths.home(), @homes[harness])

      case File.stat(Path.join(home, file), [:raw, time: :posix]) do
        {:ok, %{mtime: time}} -> {:ok, time}
        {:error, _none} -> :none
      end
    else
      _no_file_to_watch -> :unwatched
    end
  end

  defp fresh?(%{signed_in?: true, at: at}, now), do: DateTime.diff(now, at) < @fresh_s
  defp fresh?(_unknown_or_signed_out, _now), do: false

  defp ask({harness, name}) do
    with true <- Ontic.Env.get(__MODULE__, [])[:ask] != false,
         {:ok, exe} <- Executables.resolve(harness),
         {:ok, profile} <- Profiles.fetch(harness, name) do
      if home?(profile),
        do: harness |> status(exe, Profiles.process_env(harness, profile)) |> own_login(profile),
        else: own_login({:ok, false, nil, nil}, profile)
    else
      _ -> :unknown
    end
  catch
    _kind, _reason -> :unknown
  end

  # Codex refuses to start for a home that nobody made yet.
  defp home?(%{home: nil}), do: true
  defp home?(%{home: home}), do: File.exists?(home, [:raw])

  # A profile with variables of its own can work with no login the CLI knows of.
  defp own_login({:ok, false, _name, _key}, %{env: [_ | _]}), do: :unknown
  defp own_login(status, _profile), do: status

  defp status(:claude, exe, env), do: exe |> json(~w(auth status --json), env) |> claude()
  defp status(:antigravity, exe, env), do: exe |> json(~w(usage --json), env) |> antigravity()

  defp status(:codex, exe, env) do
    with {:ok, result} <- Refresh.account(exe, env), do: codex(result)
  end

  defp status(_harness, _exe, _env), do: :unknown

  # Claude exits 1 when it is signed out and answers the same JSON.
  defp json(exe, args, env) do
    with {:ok, {{out, _err}, _code}} <-
           Cmd.run_group(exe, args, env: env, cd: "/", timeout: 8_000, separate_stderr?: true),
         {:ok, json} <- Jason.decode(out),
         do: json
  end

  @doc false
  def claude(%{"loggedIn" => true} = status) do
    {:ok, true, name(status["email"], status["orgName"]),
     key(:claude, status["email"], status["orgId"])}
  end

  def claude(%{"loggedIn" => false}), do: {:ok, false, nil, nil}
  def claude(_other), do: :unknown

  @doc false
  def codex(%{"account" => %{"type" => _} = account} = result) do
    organization =
      with %{} = routing <- result["workspaceRouting"], do: routing["chatgptAccountId"]

    {:ok, true, name(account["email"], account["workspaceName"]),
     key(:codex, account["email"], organization)}
  end

  def codex(%{"account" => nil, "requiresOpenaiAuth" => true}), do: {:ok, false, nil, nil}
  def codex(_other), do: :unknown

  @doc """
  An account's `name` as a linked machine sent it, without an organization
  that only repeats its owner. One on an older release may still send it.
  """
  @spec clean(String.t() | nil) :: String.t() | nil
  def clean(name) do
    {email, organization} = parts(name)
    name(email, organization)
  end

  @doc "The short form of an account's `name`: its organization, else its email."
  @spec short(String.t() | nil) :: String.t() | nil
  def short(name) do
    {email, organization} = parts(name)
    organization || email
  end

  # An organization's own name may hold a comma, so only an email splits off.
  defp parts(nil), do: {nil, nil}

  defp parts(name) do
    [first | rest] = String.split(name, ", ", parts: 2)
    if first =~ "@", do: {first, List.first(rest)}, else: {nil, name}
  end

  defp name(email, organization) do
    organization = if not own?(email, organization), do: organization

    case Enum.filter([email, organization], &text?/1) do
      [] -> nil
      known -> Enum.join(known, ", ")
    end
  end

  # The organization a login gets for itself says nothing beside its email:
  # "Personal", or one named after the email.
  defp own?(email, organization) do
    if text?(email) and text?(organization) do
      organization = String.downcase(organization)

      organization in ["personal", "personal workspace"] or
        String.starts_with?(organization, String.downcase(email))
    else
      false
    end
  end

  defp key(harness, email, organization) do
    if text?(email) and text?(organization) do
      said = Jason.encode!([harness, String.downcase(email), organization])
      :sha256 |> :crypto.hash(said) |> Base.url_encode64(padding: false)
    end
  end

  defp text?(value), do: is_binary(value) and value != ""

  defp antigravity(%{"status" => "SUCCESS", "command" => %{"name" => "usage"}}),
    do: {:ok, true, nil, nil}

  defp antigravity(_other), do: :unknown
end
