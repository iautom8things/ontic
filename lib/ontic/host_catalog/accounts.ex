defmodule Ontic.HostCatalog.Accounts do
  @moduledoc """
  The account each profile on this machine is signed in with
  (ontic.platform.profile_accounts), from its CLI's own answer: `claude auth
  status --json`, Codex's `account/read` and `agy usage --json`. No prompt
  runs and no login file is read. Antigravity names no account.

  Only a CLI that says it has no login makes a profile signed out. One that
  fails, answers late or gets its login from the profile's own variables stays
  unknown and pickable.

  A signed-in answer holds for 30 minutes. The rest are asked again at every
  scan, so a new login shows at the next one.
  """

  alias Ontic.Harness.Models.Refresh
  alias Ontic.Ops.Cmd
  alias Ontic.Runtime.{Executables, Profiles}

  @type account :: %{signed_in?: boolean(), name: String.t() | nil, at: DateTime.t()}
  @type accounts :: %{{atom(), String.t()} => account()}

  @timeout to_timeout(second: 10)
  @at_once 4
  @fresh_s 30 * 60

  @doc "The longest `read/3` takes for `profiles`, in milliseconds."
  def deadline_ms(profiles) do
    count = profiles |> Map.values() |> Enum.map(&length/1) |> Enum.sum()
    ceil(count / @at_once) * @timeout + 1_000
  end

  @doc """
  The accounts of `profiles` (each harness's names). `known` holds the last
  answers, and `ask` answers `{:ok, signed_in?, name}` or `:unknown` for one pair.
  """
  @spec read(%{atom() => [String.t()]}, accounts(), ({atom(), String.t()} -> term())) ::
          accounts()
  def read(profiles, known, ask \\ &ask/1) do
    now = DateTime.utc_now()
    pairs = for {harness, names} <- profiles, name <- names, do: {harness, name}
    {kept, asked} = Enum.split_with(pairs, &fresh?(known[&1], now))

    answers =
      asked
      |> Task.async_stream(ask,
        timeout: @timeout,
        on_timeout: :kill_task,
        max_concurrency: @at_once
      )
      |> Enum.zip(asked)

    for {{:ok, {:ok, signed_in?, name}}, pair} <- answers,
        into: Map.take(known, kept),
        do: {pair, %{signed_in?: signed_in?, name: name, at: now}}
  end

  defp fresh?(%{signed_in?: true, at: at}, now), do: DateTime.diff(now, at) < @fresh_s
  defp fresh?(_unknown_or_signed_out, _now), do: false

  defp ask({harness, name}) do
    with true <- Ontic.Env.get(__MODULE__, [])[:ask] != false,
         {:ok, exe} <- Executables.resolve(harness),
         {:ok, profile} <- Profiles.fetch(harness, name) do
      if home?(profile),
        do: harness |> status(exe, Profiles.process_env(harness, profile)) |> own_login(profile),
        else: own_login({:ok, false, nil}, profile)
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
  defp own_login({:ok, false, _name}, %{env: [_ | _]}), do: :unknown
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
    name = Enum.filter([status["email"], status["orgName"]], &(is_binary(&1) and &1 != ""))
    {:ok, true, if(name != [], do: Enum.join(name, ", "))}
  end

  def claude(%{"loggedIn" => false}), do: {:ok, false, nil}
  def claude(_other), do: :unknown

  @doc false
  def codex(%{"account" => %{"email" => email}}) when is_binary(email), do: {:ok, true, email}
  def codex(%{"account" => %{"type" => _}}), do: {:ok, true, nil}

  def codex(%{"account" => nil, "requiresOpenaiAuth" => true}), do: {:ok, false, nil}
  def codex(_other), do: :unknown

  defp antigravity(%{"status" => "SUCCESS", "command" => %{"name" => "usage"}}),
    do: {:ok, true, nil}

  defp antigravity(_other), do: :unknown
end
