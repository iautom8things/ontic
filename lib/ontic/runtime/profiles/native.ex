defmodule Ontic.Runtime.Profiles.Native do
  @moduledoc "The default account of each native CLI. Only catalog scans run probes."
  alias Ontic.Ops.Disk
  alias Ontic.Runtime.{ChildEnv, Executables, HookPlan}
  alias Ontic.Runtime.Profiles.Registry
  alias Ontic.Secrets.Builtin

  @versions %{
    claude: ~r/\A(\d+\.\d+\.\d+) \(Claude Code\)\s*\z/,
    codex: ~r/\Acodex-cli (\d+\.\d+\.\d+)\s*\z/,
    antigravity: ~r/\A(\d+\.\d+\.\d+)\s*\z/,
    grok: ~r/\Agrok (\d+\.\d+\.\d+)(?: \([a-f0-9]+\))?(?: \[stable\])?\s*\z/
  }

  @harnesses Map.keys(@versions)

  # These keep their login in the home folder. Claude does not on macOS, where it
  # looks for another login once CLAUDE_CONFIG_DIR is set, so one folder proves nothing.
  @folder_logins [:codex, :grok]
  @segment ~r/\A[A-Za-z0-9][A-Za-z0-9_-]*\z/

  defp config, do: Ontic.Env.get(__MODULE__, [])
  def home(harness \\ :codex)
  def home(:codex), do: config()[:home] || Path.join(Ontic.Paths.home(), ".codex")
  def home(:antigravity), do: Ontic.Harness.Antigravity.home()
  def home(harness), do: Path.join(Ontic.Paths.home(), ".#{harness}")

  def fetch(harness, "default") when harness in @harnesses do
    home = home(harness)
    {:ok, %{home: home, env_home: home, env: []}}
  end

  def fetch(:antigravity, "personal"), do: fetch(:antigravity, "default")

  def fetch(harness, name) do
    if same_account?(harness, name),
      do: fetch(harness, "default"),
      else: {:error, {:unknown_profile, harness, name}}
  end

  @doc """
  Whether the profile `name` is the default account: both homes are one existing folder.
  The profile registry names the home of `name`. Without an entry it is the folder beside
  the default home, such as `.codex-team`, and only when the default home is a link to it.
  """
  @spec same_account?(atom(), String.t()) :: boolean()
  def same_account?(harness, name) when harness in @folder_logins and is_binary(name) do
    home = home(harness)

    with true <- Regex.match?(@segment, name),
         {:ok, named} <- named_home(harness, name, home),
         {:ok, folder} <- folder(home),
         {:ok, ^folder} <- folder(named) do
      true
    else
      _ -> false
    end
  end

  def same_account?(_harness, _name), do: false

  # Extra variables of an entry can name another account, and a native launch drops them.
  defp named_home(harness, name, home) do
    case Registry.fetch(harness, name) do
      {:ok, %{home: named, env: []}} ->
        {:ok, named}

      {:error, {:no_registry, ^harness}} ->
        linked_sibling(harness, name, home)

      {:error, {:unknown_profile, ^harness, ^name}} ->
        linked_sibling(harness, name, home)

      _ ->
        :error
    end
  end

  defp linked_sibling(harness, name, home) do
    with {:ok, _target} <- Disk.read_link(home),
         do: {:ok, Path.join(Path.dirname(home), ".#{harness}-#{name}")}
  end

  defp folder(path) do
    with {:ok, real} <- Disk.realpath(path),
         {:ok, %{type: :directory}} <- Disk.stat(real),
         do: {:ok, real}
  end

  def report(harness) do
    case Ontic.HostCatalog.snapshot().readiness do
      %{harnesses: rows} -> rows[harness]
      report when harness == :codex -> report
      _ -> nil
    end
  end

  def public(%{harnesses: rows} = report) do
    Map.put(
      public(Map.delete(report, :harnesses)),
      :harnesses,
      Map.new(rows, fn {h, row} -> {h, public(row)} end)
    )
  end

  def public(report), do: Map.delete(report, :executable)

  def probe(harness \\ :codex) do
    scanner = Ontic.Secrets.impl() == Builtin and Builtin.self_test() == :ok

    base = %{
      os: :os.type() |> elem(1) |> Atom.to_string(),
      os_version: :os.version() |> Tuple.to_list() |> Enum.join("."),
      profile: "default",
      modes: [],
      ready: false,
      installed: false,
      account: "Unknown",
      hook: false,
      sandbox: false,
      scanner: if(scanner, do: "Built-in patterns", else: "Unavailable")
    }

    # A program the owner turned off is not started, not even to ask its version.
    with false <- Ontic.Instances.Harnesses.off?(harness),
         {:ok, exe, _stat} <- Executables.candidate(harness),
         env = ChildEnv.for_harness(harness, home(harness)),
         {:ok, {output, 0}} <- command(exe, ["--version"], env),
         [_, version] <- Regex.run(@versions[harness], output) do
      result =
        Map.merge(base, %{executable: exe, version: version, installed: true})

      verify(harness, result, env, scanner)
    else
      _ -> base
    end
  end

  defp verify(:codex, result, env, scanner) do
    case HookPlan.intact?() && Ontic.Harness.Models.Refresh.native_probe(result.executable, env) do
      {:ok, account, hook, sandbox} ->
        ready = scanner and account == "Signed in" and hook and sandbox

        %{
          result
          | account: account,
            hook: hook,
            sandbox: sandbox,
            ready: ready,
            modes: if(ready, do: [:ask, :run_free], else: [])
        }

      _ ->
        result
    end
  end

  # An update of the CLI never turns the harness off: Ontic asks only who is
  # signed in.
  defp verify(harness, result, env, scanner) do
    if signed_in?(harness, result.executable, env) do
      modes = if scanner, do: [:ask, :run_free], else: []
      %{result | account: "Signed in", ready: scanner, modes: modes}
    else
      %{result | account: "Sign in required"}
    end
  end

  defp signed_in?(:grok, exe, env), do: Ontic.Harness.ACP.Canary.signed_in?(exe, env)

  defp signed_in?(harness, exe, env) do
    args = if harness == :claude, do: ["auth", "status", "--json"], else: ["usage", "--json"]

    with {:ok, {output, 0}} <- command(exe, args, env),
         {:ok, json} <- Jason.decode(output) do
      account?(harness, json)
    else
      _ -> false
    end
  end

  defp account?(:claude, %{"loggedIn" => true}), do: true

  defp account?(:antigravity, %{
         "status" => "SUCCESS",
         "command" => %{"name" => "usage", "data" => %{"groups" => [_ | _]}}
       }),
       do: true

  defp account?(_, _), do: false

  defp command(exe, args, env),
    do: Ontic.Ops.Cmd.run_group(exe, args, env: env, cd: "/", timeout: 8000)
end
