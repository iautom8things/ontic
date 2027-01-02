defmodule Ontic.Runtime.Profiles do
  @moduledoc """
  Starter hosts use each CLI's default account. Existing hosts and explicit
  registry roots use the profile manager. Ontic reads them and never writes a profile file.

  Each registry is `<harness>-profiles/config.json` in the registry root,
  with `profiles.<name>.config_dir` naming the profile's home and an
  optional `profiles.<name>.env` map of extra variables for its launches.
  The root is `config :ontic, Ontic.Runtime.Profiles, root: ...`, and by
  default the XDG config directory that holds Ontic's own config root, which
  is where the profile manager keeps the registries on the host. Tests point it
  at a tmp copy.

  Antigravity has one home and no registry, so it has one login, named
  `default` on every host, which resolves to no home and no env. Before
  2026-12-28 that login was named `personal`. What still names it so runs on
  the same login (`same_login?/3`), and `Ontic.Domains.Antigravity` keeps its
  mark.
  """

  alias Ontic.Runtime.Profiles.{Native, Registry}
  def native?, do: Ontic.Instances.starter?() and not Keyword.has_key?(config(), :root)

  @doc "Starter Codex runs Ontic's own hook, and in Ask its sandbox, including named profiles."
  def native_policy?(harness), do: harness == :codex and Ontic.Instances.starter?()

  @doc "Whether Ontic starts `harness` with a clean environment instead of its own."
  def clean_env?(harness), do: native?() or native_policy?(harness)

  @registries %{claude: "claude-profiles", codex: "codex-profiles", grok: "grok-profiles"}

  @native_homes %{claude: {"CLAUDE_CONFIG_DIR", ".claude"}, codex: {"CODEX_HOME", ".codex"}}

  # What a harness Ontic starts outside a session must not inherit from an
  # agent's shell, or it takes itself for a nested child of that agent.
  @nested ~w(CLAUDECODE CLAUDE_CODE_CHILD_SESSION CLAUDE_CODE_ENTRYPOINT CLAUDE_CODE_SESSION_ID
             CLAUDE_CODE_MESSAGING_SOCKET CLAUDE_CODE_MESSAGING_TOKEN CLAUDE_PID
             CODEX_THREAD_ID AGENT_SHELL_CONTEXT)

  @type profile :: %{
          home: Path.t() | nil,
          env_home: Path.t() | nil,
          env: [{String.t(), String.t()}]
        }

  @doc """
  The env for a Claude or Codex process Ontic starts on `profile` (as
  `fetch/2` answers it) outside a session: the profile's home and its
  extra variables, with the variables an agent's shell sets unset.
  """
  @spec process_env(atom(), profile()) :: [:clear | {String.t(), String.t() | false}]
  def process_env(harness, profile) do
    if clean_env?(harness),
      do: Ontic.Runtime.ChildEnv.for_harness(harness, profile.home),
      else: legacy_env(harness, profile)
  end

  defp legacy_env(harness, profile) do
    var = if harness == :claude, do: "CLAUDE_CONFIG_DIR", else: "CODEX_HOME"
    home = if profile.env_home, do: [{var, profile.env_home}], else: []

    Ontic.Runtime.ChildEnv.scrub_exec_env(home ++ profile.env ++ Enum.map(@nested, &{&1, false}))
  end

  @doc "Whether the profile manager runs the harnesses without profiles on this host."
  @spec profileless?() :: boolean()
  def profileless? do
    case System.get_env("AGENTIC_PROFILELESS") do
      value when value in ~w(1 true yes TRUE YES) ->
        true

      value when value in ~w(0 false no FALSE NO) ->
        false

      _ ->
        File.exists?(
          Path.join([xdg_config_home(), Ontic.Compat.HostDefaults.registry(), "profileless"]),
          [:raw]
        )
    end
  end

  defp xdg_config_home do
    case System.get_env("XDG_CONFIG_HOME") do
      value when value in [nil, ""] -> Path.join(Ontic.Paths.home(), ".config")
      value -> value
    end
  end

  @doc "The active profile names for a harness, in name order."
  @spec list(Ontic.Harness.harness()) :: [String.t()]
  def list(harness) do
    if native?(),
      do: Map.get(Ontic.HostCatalog.snapshot().profiles, harness, []),
      else: legacy_list(harness)
  end

  defp legacy_list(:antigravity) do
    if not Ontic.Instances.starter?() or installed_on_host?(:antigravity, "default"),
      do: ["default"],
      else: []
  end

  defp legacy_list(harness) do
    if Map.has_key?(@native_homes, harness) and profileless?() do
      ["default"]
    else
      Registry.list(harness)
    end
  end

  @doc """
  The name `profile` of `harness` has now. Antigravity's one login was `personal` before it
  was `default`, whatever account it was.
  """
  @spec current_name(atom(), String.t() | nil) :: String.t() | nil
  def current_name(:antigravity, "personal"), do: "default"
  def current_name(_harness, profile), do: profile

  @doc "Whether two profile names of `harness` are one login."
  @spec same_login?(atom(), String.t() | nil, String.t() | nil) :: boolean()
  def same_login?(harness, one, other),
    do: current_name(harness, one) == current_name(harness, other)

  @doc """
  Resolves a named profile to its history home, the home to set in the
  launch environment, and its extra environment variables.
  """
  @spec fetch(Ontic.Harness.harness(), String.t()) :: {:ok, profile()} | {:error, term()}
  def fetch(harness, name) do
    if native?(), do: Native.fetch(harness, name), else: legacy_fetch(harness, name)
  end

  defp legacy_fetch(:antigravity, _name), do: {:ok, %{home: nil, env_home: nil, env: []}}

  defp legacy_fetch(harness, name) do
    if Map.has_key?(@native_homes, harness) and profileless?() do
      native_profile(harness, name)
    else
      Registry.fetch(harness, name)
    end
  end

  @doc """
  Whether this host can launch `profile` on `harness`: Claude, Codex and Grok
  when `fetch/2` resolves the profile, and Antigravity when its selected
  binary or shim exists.
  `config :ontic, Ontic.Runtime.Profiles, check_installed: false` answers
  true for every pair, so tests need no registry on disk.
  """
  @spec installed?(Ontic.Harness.harness(), String.t()) :: boolean()
  def installed?(harness, profile) do
    if Keyword.get(config(), :check_installed, true),
      do:
        if(native?(),
          do: listed?(list(harness), harness, profile),
          else: installed_on_host?(harness, profile)
        ),
      else: true
  end

  @doc "Whether `profile` is one of the logins `names`, also as another name of the default one."
  @spec listed?([String.t()], atom(), String.t()) :: boolean()
  def listed?(names, harness, profile) do
    Enum.any?(names, &same_login?(harness, &1, profile)) or
      ("default" in names and default_account?(harness, profile))
  end

  @doc """
  Whether the named `profile` launches on the CLI's default account, because both are one
  folder on a host without a registry root (`Native.same_account?/2`). It reads the disk.
  """
  @spec default_account?(atom() | String.t(), String.t()) :: boolean()
  def default_account?(harness, profile),
    do: profile != "default" and native?() and Native.same_account?(harness, profile)

  defp installed_on_host?(:antigravity, _profile) do
    case Ontic.Runtime.Executables.resolve(:antigravity) do
      {:ok, path} -> File.regular?(path)
      {:error, _} -> false
    end
  end

  defp installed_on_host?(harness, profile), do: match?({:ok, _}, fetch(harness, profile))

  defp native_profile(harness, "default") do
    {var, default} = Map.fetch!(@native_homes, harness)

    home =
      case System.get_env(var) do
        value when value in [nil, ""] -> Path.join(Ontic.Paths.home(), default)
        value -> Path.expand(value)
      end

    {:ok, %{home: home, env_home: nil, env: []}}
  end

  defp native_profile(harness, name), do: {:error, {:unknown_profile, harness, name}}

  @doc "The registry file of `harness`."
  @spec registry_path(Ontic.Harness.harness()) :: Path.t()
  def registry_path(harness),
    do: Path.join([root(), Map.fetch!(@registries, harness), "config.json"])

  @doc """
  The names in secret-env's names file (`secret-env/names` in the registry
  root), one `NAME<TAB>SOURCE<TAB>COMMANDS` line each. A missing file lists
  none.
  """
  @spec secret_env_names() :: [String.t()]
  def secret_env_names do
    path = Keyword.get(config(), :secret_names, Path.join([root(), "secret-env", "names"]))

    case File.read(path) do
      {:ok, text} ->
        for line <- String.split(text, "\n"),
            [name | _] = String.split(line, "\t"),
            Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, name),
            uniq: true,
            do: name

      {:error, _} ->
        []
    end
  end

  @doc "The registry root."
  @spec root() :: Path.t()
  def root,
    do: Keyword.get_lazy(config(), :root, fn -> Path.dirname(Ontic.Paths.config_dir()) end)

  defp config, do: Ontic.Env.get(__MODULE__, [])
end
