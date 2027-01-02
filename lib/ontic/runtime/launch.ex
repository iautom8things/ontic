defmodule Ontic.Runtime.Launch do
  @moduledoc """
  What a session's harness process runs with: the executable, argv, env, cwd
  and, for Claude, the MCP config file (ontic.decision.one_launch_path).

  `build/3` is pure. Equal inputs give an equal launch, and it writes no
  file and starts no process; `Ontic.Runtime.start_session/2` writes the
  MCP config and starts the process. It reads the profile registries
  through `Ontic.Runtime.Profiles`. Native launches resolve the executable again
  and, for Codex, check the packaged hook.

    * Starter Codex uses a session-only Ontic hook, and in Ask me a workspace
      sandbox, even with a registry. A starter with no registry gives every
      harness a clean environment. The remaining defaults describe hosts with
      a registry.
    * The legacy executable is the agent shim of the harness by absolute path, from
      the shim directory (the profile manager's bin/agent-shims on the host),
      never `cl` or `gx` and never a bare name left to PATH. Grok has no
      shim yet, so it runs from its configured absolute path, and every name
      in secret-env's names file is unset in its env.
    * The env carries `ONTIC_SESSION`, `ONTIC_MCP_URL`, `ONTIC_MCP_TOKEN`
      and `ONTIC_GATE_URL` on the agent endpoint (127.0.0.1:4849 in
      production), the profile home (`CLAUDE_CONFIG_DIR`, `CODEX_HOME` or
      `GROK_HOME`) and the profile's env entries. It unsets the markers of
      an agent's tool shell (`CLAUDECODE`, `CLAUDE_CODE_CHILD_SESSION`,
      the parent's session id and messaging socket, `CODEX_THREAD_ID`,
      `AGENT_SHELL_CONTEXT`), which the BEAM inherits when an agent starts
      it, so a session launches as it does under launchd and the agent shim
      never reads it as an agent's nested launch.
    * The cwd is the project's workdir, the chief of staff's chief/ workdir
      or the ticket's worktree, never a caller's choice.
    * No legacy harness runs inside an OS write fence (ontic.decision.friction_floor):
      Codex runs with sandbox danger-full-access, Claude gets no sandbox
      settings and agy gets no `--sandbox`. The one exception is an eval that
      was given a clean room (`:room`): its whole program runs behind the
      room's wall (`command/2`, `Ontic.Evals.Room.Fence`).
    * Claude and Codex get the signed mcpd launch credential in
      `ONTIC_MCPD_SESSION_TOKEN` when they mount mcpd. Claude also gets
      `ONTIC_MCPD_TOKEN` for mcpd's client token. Antigravity and Grok pass
      the signed credential in their ACP mount headers.
    * Claude's MCP config file sits under the state root's mcp/ directory,
      outside the session's cwd. It references the Ontic bearer and mcpd
      credentials through the environment (S0b). With
      `claude_mcp_env_expansion: false` it holds the values, says so in
      `holds_token?` and is deleted at session end. Its servers are exactly
      `ontic` and the definition's mcpd mounts. `--strict-mcp-config` keeps
      every other server out, unless the owner switched on the program's own
      (`:own_servers`, `Ontic.OwnServers`).
    * A definition with `builtin_tools` false gets no harness tool of its
      own, only its MCP servers (ontic.runtime.session.req.launch_builtin_tools_off).
      Claude takes `--tools ""`, so it offers no Bash, Read, Write or any
      other built-in tool. Codex, Antigravity and Grok cannot switch theirs
      off, so `build/3` refuses that definition on them with
      `{:error, {:builtin_tools_on, harness}}` and nothing starts.
    * The launch carries the definition's permission and mcpd mounts, which
      the harness module turns into its permission flags and MCP-set check.
      `Ontic.Runtime.start_session/2` puts the session's own mode (`:ask` or
      `:gate_answered`) in its place for a session reopened in place after
      the owner picked another permission.
    * The instructions are the definition's, then the house writing rule
      (`Ontic.Agents.WritingRule`), then the house routing lines
      (`Ontic.Agents.HouseLines`) for the version's grants, and for a
      Claude session in Code Mode the line to batch its calls, and the line
      on where its harness publishes a page, so every agent
      and worker on every harness gets them through the channel it reads
      instructions from.
    * Antigravity gets a hook of Ontic's own in a folder it adds with
      `--add-dir`, so that it asks before every MCP call
      (`Ontic.Harness.Antigravity.Hook`). `Ontic.Runtime.start_session/2`
      writes it.
    * The effort level a session names (`:effort`, from `helpers.ask`)
      goes to Claude as `--effort <level>` and to Codex as
      `-c model_reasoning_effort="<level>"`. Antigravity and Grok take it as
      the model's suffix (gemini-4-neon-xhigh), which their `configure/2`
      splits into the model and its thinking level.
    * The host can disable skills that start agents outside Ontic.
      Each session applies the hidden skills from the host settings:
      Claude takes `--settings` with `skillOverrides` and Codex
      `-c skills.config=[...]`, each proven by a recorded probe
      (test/fixtures/claude/probe_ow_hide.jsonl,
      test/fixtures/codex/probe_ow_skills_hide.jsonl). Antigravity reads
      `.agents/skills.json` in its cwd, which
      `Ontic.Runtime.start_session/2` updates (`skills_json/1`).
    * Claude runs in Code Mode while `config :ontic, :claude_code_mode` is
      true: the same `--settings` carries
      `env.CLAUDE_CODE_EXPERIMENTAL_CODE_MODE`, the one place `claude -p`
      reads it (test/fixtures/claude/probe_cm_activation.jsonl). A
      definition with its built-in tools off goes without it.
    * The version's `skills` are the agent's pinned skills (`:skills`),
      hidden ones left out. No harness takes a list of skills to load, so
      the pins only order the session's command catalog and name the ones
      its harness did not report (`Ontic.Commands.catalog/2`).

  Inspecting a launch omits argv, env, and the mcpd credentials.

  Config, `config :ontic, Ontic.Runtime.Launch`: `:shim_dir` (default:
  the directory of the shims `Ontic.Ops.Health` checks), `:grok` (the Grok
  executable), `:agent_url` (default: 127.0.0.1 on the agent endpoint's
  port) and `:claude_mcp_env_expansion` (default true).
  """

  alias Ontic.Agents.{HouseLines, WritingRule}
  alias Ontic.Artifacts.Exoterm
  alias Ontic.Evals.Layers
  alias Ontic.Evals.Room.Fence
  alias Ontic.Harness.Antigravity.Hook
  alias Ontic.Mcpd.Keys
  alias Ontic.Runtime.{Profiles, Executables, HookPlan, ChildEnv}

  # argv, env and the profile home never reach a log line through inspect.
  @derive {Inspect, only: [:session_id, :harness, :kind]}
  @enforce_keys [:session_id, :harness, :executable, :argv, :env, :cwd]
  defstruct [
    :session_id,
    :harness,
    :kind,
    :executable,
    :argv,
    :env,
    :cwd,
    :model,
    :effort,
    :service_tier,
    :access_program,
    :profile,
    :profile_home,
    :instructions,
    :resume_id,
    :mcp_config,
    :hook,
    :mcpd,
    :codex_mcp_plan,
    :permission,
    :room,
    :own_servers,
    :notice,
    layers: [],
    native?: false,
    plan_tool?: false,
    mcpd_mounts: [],
    skills: [],
    autonomy: %{}
  ]

  @type mcp_config :: %{path: Path.t(), contents: String.t(), holds_token?: boolean()}

  @type t :: %__MODULE__{
          session_id: String.t(),
          harness: Ontic.Harness.harness(),
          kind: atom(),
          executable: Path.t(),
          argv: [String.t()],
          env: [:clear | {String.t(), String.t() | false}],
          cwd: Path.t(),
          model: String.t() | nil,
          effort: String.t() | nil,
          service_tier: String.t() | nil,
          access_program: String.t() | nil,
          profile: String.t(),
          profile_home: Path.t() | nil,
          instructions: String.t(),
          layers: [Layers.layer()],
          plan_tool?: boolean(),
          resume_id: String.t() | nil,
          mcp_config: mcp_config() | nil,
          hook: Hook.t() | nil,
          mcpd: map() | nil,
          codex_mcp_plan: Ontic.Harness.Codex.mcp_plan() | nil,
          permission: :run_free | :ask | :gate_answered | nil,
          room: Fence.room() | nil,
          own_servers:
            Ontic.OwnServers.Claude.plan()
            | Ontic.OwnServers.Codex.plan()
            | Ontic.OwnServers.Antigravity.plan()
            | nil,
          notice: String.t() | nil,
          mcpd_mounts: [String.t()],
          skills: [String.t()],
          autonomy: map()
        }

  @homes %{claude: "CLAUDE_CONFIG_DIR", codex: "CODEX_HOME", grok: "GROK_HOME"}

  # Where each program keeps its things in the empty home of a clean room.
  @room_homes %{claude: ".claude", codex: ".codex", antigravity: ".gemini", grok: ".grok"}

  # The markers of an agent's tool shell (Claude's, Codex's, agy's). A BEAM
  # an agent started, such as make e2e in a stage session, holds them. An
  # Ontic session is nobody's nested launch: with them, the agent shim
  # refuses a hook-less launch and Claude inherits the parent's session id.
  @agent_shell ~w(CLAUDECODE CLAUDE_CODE_CHILD_SESSION CLAUDE_CODE_ENTRYPOINT CLAUDE_CODE_SESSION_ID
                  CLAUDE_CODE_MESSAGING_SOCKET CLAUDE_CODE_MESSAGING_TOKEN CLAUDE_PID
                  CODEX_THREAD_ID AGENT_SHELL_CONTEXT)

  @doc """
  The launch of `session` for the definition `version` on `project` (nil
  for the chief of staff).

  `version` gives the harness, model, profile and instructions. `session`
  is a map with `:id`, `:kind`, `:token` (the bearer), and where they
  apply `:worktree` (a worker's git worktree), `:resume_id` (the harness
  session to resume), `:effort` (the effort level to run at) and `:mcpd`
  (the credentials Runtime prepared for the mcpd mounts). Returns
  `{:ok, launch}` or `{:error, reason}`.
  """
  @spec build(map(), map(), Ontic.Projects.Project.t() | nil) :: {:ok, t()} | {:error, term()}
  def build(version, session, project) do
    harness = version.harness

    with :ok <- builtin_tools(harness, version),
         {:ok, executable} <- executable(harness),
         {:ok, profile} <- Profiles.fetch(harness, version.profile),
         {:ok, cwd} <- cwd(session, project) do
      mcp_config = mcp_config(harness, version, session, cwd)
      hook = if harness == :antigravity, do: Hook.new(session.id)
      effort = Map.get(session, :effort)
      mounts = Ontic.Agents.Version.normalize_mounts(Map.get(version, :mcpd_mounts))

      kind = Map.get(session, :kind, :chat)
      # A trial reads what the chat it stands for reads.
      lines = Ontic.Evals.StandIns.plays(Map.put(session, :kind, kind))
      autonomy = Ontic.Autonomy.effective(project, version)
      layers = layers(version, lines, project, Map.get(session, :plan_tool_known?, false))
      room = room(session)
      home = room_home(room, harness)

      permission =
        if Profiles.native_policy?(harness),
          do: Map.get(version, :permission) || :ask,
          else: Map.get(version, :permission)

      {:ok,
       %__MODULE__{
         native?: Profiles.native_policy?(harness),
         session_id: session.id,
         harness: harness,
         kind: kind,
         executable: executable,
         argv:
           argv(harness, version, session, mcp_config) ++
             hook_argv(hook) ++ effort_argv(harness, effort),
         env: harness |> env(version, session, profile) |> room_env(room, harness),
         cwd: cwd,
         model: model(harness, version.model, effort),
         effort: effort,
         service_tier: Map.get(session, :service_tier),
         access_program: Map.get(session, :access_program),
         profile: version.profile,
         profile_home: home || profile.home,
         room: room,
         instructions: Enum.map_join(layers, & &1.text),
         layers: layers,
         plan_tool?: plan_tool?(version),
         resume_id: Map.get(session, :resume_id),
         mcp_config: mcp_config,
         hook: hook,
         mcpd: mcpd(session),
         own_servers: session[:own_servers],
         permission: permission,
         mcpd_mounts: mounts,
         skills: Enum.uniq(Map.get(version, :skills) || []),
         autonomy: autonomy
       }}
    end
  end

  @doc """
  The instructions a session of `kind` on `version` launches with, as the
  layers they are made of (`Ontic.Evals.Layers`). Joined, they are the text.
  `plan?` asks the agent to keep a step list, for a program known to have the
  tool for it (`Ontic.Harness.PlanTool`).
  """
  @spec layers(map(), atom(), Ontic.Projects.Project.t() | nil, boolean()) :: [Layers.layer()]
  def layers(version, kind, project, plan? \\ false) do
    grants = Ontic.Tools.held(version, kind)
    mounts = Ontic.Agents.Version.normalize_mounts(Map.get(version, :mcpd_mounts))

    opts = [
      code_mode?: version.harness == :claude and builtin_tools?(version) and code_mode?(),
      harness: if(artifacts?(version, kind), do: version.harness),
      exoterm?: Exoterm.mount() in mounts,
      desktop: if(artifacts?(version, kind), do: Ontic.Desktop.driver()),
      terminals?: Ontic.Tools.terminals?(version, kind),
      memory?: kind not in [:eval, :side_chat, :extractor],
      plan?: plan? and plan_tool?(version) and kind not in [:eval, :side_chat, :extractor],
      runs_workers?: Ontic.Tools.grants?(Map.get(version, :tools) || [], "workers.start"),
      autonomy: Ontic.Autonomy.effective(project, version)
    ]

    version
    |> Map.get(:instructions)
    |> Ontic.Agents.Seeds.launch_instructions(kind)
    |> maybe_writing_rule(kind)
    |> HouseLines.append(grants, opts)
    |> Layers.split(
      house_lines: grants |> HouseLines.text(opts) |> Ontic.Tools.wire_text(),
      writing_rule: WritingRule.text()
    )
  end

  @doc """
  `version` with Exoterm's mount added for a session of `kind` on a harness
  that hosts no artifacts of its own (Codex, Antigravity, Grok), when mcpd
  on this machine serves it to the version's profile and policy allows mounts
  (ontic.artifacts.exoterm_mount). `Ontic.Runtime.start_session/2` launches
  with it; the stored definition never changes. A definition that names the
  mount keeps it once, one with its built-in tools off gets no tool it did
  not name, and an eval or an extractor runs with its own set.
  """
  @spec with_exoterm(map(), atom(), Ontic.HostCatalog.snapshot()) :: map()
  def with_exoterm(version, kind, host \\ Ontic.HostCatalog.snapshot())

  def with_exoterm(%{harness: harness} = version, kind, host)
      when harness in [:codex, :antigravity, :grok] do
    mounts = Ontic.Agents.Version.normalize_mounts(Map.get(version, :mcpd_mounts))
    mount = Exoterm.mount()

    if not Profiles.native_policy?(harness) and artifacts?(version, kind) and
         mount not in mounts and serves?(host, mount, version),
       do: %{version | mcpd_mounts: mounts ++ [mount]},
       else: version
  end

  def with_exoterm(version, _kind, _host), do: version

  defp serves?(%{mcpd_off?: true}, _mount, _version), do: false

  defp serves?(host, name, version) do
    case Enum.find(host.mounts, &(&1.name == name)) do
      nil -> false
      %{profiles: nil} -> true
      %{profiles: profiles} -> Keys.profile_header(version.harness, version.profile) in profiles
    end
  end

  defp maybe_writing_rule(instructions, kind) when kind in [:chat, :thread, :side_chat],
    do: WritingRule.append(instructions)

  defp maybe_writing_rule(instructions, _kind), do: instructions || ""

  # A session that can make a page for the owner.
  defp artifacts?(version, kind), do: builtin_tools?(version) and kind not in [:eval, :extractor]

  @doc "The agent endpoint's base URL the env points at."
  @spec agent_url() :: String.t()
  def agent_url do
    Keyword.get_lazy(config(), :agent_url, fn ->
      port =
        Ontic.Env.get(OnticWeb.AgentEndpoint, [])
        |> Keyword.get(:http, [])
        |> Keyword.get(:port, 4849)

      "http://127.0.0.1:#{port}"
    end)
  end

  @doc """
  The executable a harness runs: its agent shim by absolute path, or Grok's
  configured path. `Ontic.Canary` launches Claude through it too.
  """
  @spec executable(Ontic.Harness.harness()) :: {:ok, Path.t()} | {:error, term()}
  def executable(harness), do: Executables.resolve(harness)

  @doc """
  The command line of `launch` with the harness's own `args`. An eval with a room runs behind
  the room's wall. Any other session runs its program as it is (ontic.runtime.session.req.launch_cwd_and_fences).
  """
  @spec command(t(), [String.t()]) :: [String.t(), ...]
  def command(%__MODULE__{kind: :eval, room: %{} = room} = launch, args) do
    gate = if launch.native? and launch.harness == :codex, do: [HookPlan.path()], else: []
    config = if launch.mcp_config, do: [launch.mcp_config.path], else: []
    hook = if launch.hook, do: Hook.paths(launch.hook), else: []
    Fence.wrap(room, [launch.executable | args], config ++ gate ++ hook)
  end

  def command(%__MODULE__{} = launch, args), do: [launch.executable | args]

  defp room(%{kind: :eval, room: %{} = room}), do: room
  defp room(_session), do: nil

  @doc "Where `harness` keeps its things in the home of `room`."
  @spec room_home(Fence.room() | nil, Ontic.Harness.harness()) :: Path.t() | nil
  def room_home(nil, _harness), do: nil
  def room_home(room, harness), do: Path.join(room.home, Map.fetch!(@room_homes, harness))

  # In a room the program gets Ontic's own names and no login, neither a file nor a variable of
  # the profile: the agent has a shell and an open network, so it could read and send one.
  defp room_env(env, nil, _harness), do: env

  defp room_env(env, room, harness) do
    kept =
      for {name, value} <- List.delete(env, :clear),
          is_binary(value) and String.starts_with?(name, "ONTIC_"),
          do: {name, value}

    home = with name when name != nil <- @homes[harness], do: {name, room_home(room, harness)}
    Fence.env(room, List.wrap(home) ++ kept)
  end

  @doc """
  The cwd of a session: a worker's git worktree, the project's workdir, or
  the chief of staff's chief/ workdir for an agent with no project. A helper
  gets its own sibling workdir (`Ontic.Paths.helper_workdir/2`, keyed by its
  session id), so ending it never reaps its parent's or another helper's
  processes; a helper reopened in place keeps the cwd its row recorded. A
  `/btw` side chat gets a sibling workdir the same way, never its thread's. A
  thread's chat gets its sibling workdir the same way
  (`Ontic.Paths.thread_workdir/2`, keyed by its thread id), under chief/
  for a standalone thread.
  """
  @spec cwd(map(), Ontic.Projects.Project.t() | nil) :: {:ok, Path.t()} | {:error, :no_worktree}
  def cwd(%{kind: :eval, room: %{folder: folder}}, _project), do: {:ok, folder}

  def cwd(%{kind: :worker} = session, _project) do
    case Map.get(session, :worktree) do
      "/" <> _ = worktree -> {:ok, worktree}
      _ -> {:error, :no_worktree}
    end
  end

  def cwd(%{kind: :helper} = session, project) do
    case Map.get(session, :cwd) do
      "/" <> _ = cwd -> {:ok, cwd}
      _ -> {:ok, Ontic.Paths.helper_workdir(folder(project), session.id)}
    end
  end

  # A /btw side chat never runs in its thread's cwd, so ending it never
  # reaps the thread's processes.
  def cwd(%{kind: :side_chat} = session, project),
    do: {:ok, Ontic.Paths.helper_workdir(folder(project), session.id)}

  # Extractors and evals get their own sibling workdir instead of sharing the
  # project's PM workdir, so ending one never reaps the PM's processes.
  def cwd(%{kind: kind} = session, project) when kind in [:extractor, :eval] do
    case Map.get(session, :cwd) do
      "/" <> _ = cwd ->
        {:ok, cwd}

      _ ->
        slug = folder(project)

        case Ecto.UUID.cast(session.id) do
          {:ok, _uuid} ->
            {:ok, Ontic.Paths.helper_workdir(slug, session.id)}

          :error ->
            safe_id = Regex.replace(~r/[^a-zA-Z0-9_-]/, to_string(session.id), "-")
            {:ok, Path.join([Ontic.Paths.state_dir(), "helpers", "#{slug}--#{safe_id}"])}
        end
    end
  end

  def cwd(%{kind: :chat, thread_id: "" <> thread_id} = session, project) do
    case Map.get(session, :cwd) do
      "/" <> _ = cwd -> {:ok, cwd}
      _ -> {:ok, Ontic.Paths.thread_workdir(folder(project), thread_id)}
    end
  end

  def cwd(_session, nil), do: {:ok, Path.join(Ontic.Paths.state_dir(), "chief")}
  def cwd(_session, project), do: {:ok, Ontic.Paths.workdir(folder(project))}

  defp folder(nil), do: "chief"
  defp folder(project), do: Ontic.Projects.Project.folder(project)

  defp argv(:claude, version, session, mcp_config) do
    tools = if builtin_tools?(version), do: [], else: ["--tools", ""]

    own = session[:own_servers]
    strict = if match?(%{on?: true}, own), do: [], else: ["--strict-mcp-config"]

    ["--model", version.model, "--mcp-config", mcp_config.path] ++
      strict ++
      tools ++ claude_settings(builtin_tools?(version), session[:service_tier] == "fast", own)
  end

  defp argv(:codex, version, _session, _mcp_config) do
    url = agent_url() <> "/mcp"

    [
      "app-server",
      "-c",
      ~s(model="#{version.model}")
    ] ++
      if(Profiles.native_policy?(:codex),
        do: HookPlan.argv(Map.get(version, :permission) || :ask),
        else: ["-c", ~s(sandbox_mode="danger-full-access")]
      ) ++
      [
        "-c",
        ~s(mcp_servers.ontic.url="#{url}"),
        "-c",
        ~s(mcp_servers.ontic.bearer_token_env_var="ONTIC_MCP_TOKEN")
      ]
  end

  defp argv(:antigravity, _version, _session, _mcp_config) do
    if Profiles.native?(), do: ["acp", "--include-default-customizations=false"], else: ["acp"]
  end

  # Without the shared leader process that `use_leader` in Grok's config turns on. It outlives
  # this one, and runs a call whose hook nobody answers any more (req.grok_launch).
  defp argv(:grok, _version, _session, _mcp_config), do: ["agent", "--no-leader", "stdio"]

  defp hook_argv(nil), do: []
  defp hook_argv(%{dir: dir}), do: ["--add-dir", dir]

  defp effort_argv(_harness, nil), do: []
  defp effort_argv(:claude, effort), do: ["--effort", effort]
  defp effort_argv(:codex, effort), do: ["-c", ~s(model_reasoning_effort="#{effort}")]
  defp effort_argv(_harness, _effort), do: []

  # Antigravity and Grok take the effort as the model's suffix, which their
  # configure/2 splits back into model and level.
  defp model(harness, model, effort)
       when harness in [:antigravity, :grok] and is_binary(model) and is_binary(effort),
       do: model <> "-" <> effort

  defp model(_harness, model, _effort), do: model

  # One --settings for everything Ontic sets: Claude reads a single flag.
  # Code Mode needs its env entry here, not in the process env (probe
  # test/fixtures/claude/probe_cm_activation.jsonl), and runs scripts over
  # Claude's own tools, so a launch with them off goes without it.
  defp claude_settings(builtin_tools?, fast?, own) do
    settings =
      if(fast?, do: %{"fastMode" => true}, else: %{})
      |> Map.merge(own_settings(own))
      |> put_unless_empty(
        "env",
        if(builtin_tools? and code_mode?(),
          do: %{
            "CLAUDE_CODE_EXPERIMENTAL_CODE_MODE" => "1",
            # Newer models get no plan tool unasked, and without the second line one that
            # sends its steps one by one (ontic.runtime.session.req.plan_nudge).
            "CLAUDE_CODE_ENABLE_TODO_TOOLS" => "1",
            "CLAUDE_CODE_ENABLE_TASKS" => "0"
          },
          else: %{}
        )
      )

    if settings == %{}, do: [], else: ["--settings", Jason.encode!(settings)]
  end

  # What a session with its program's own servers leaves out (Ontic.OwnServers.Claude).
  defp own_settings(%{on?: true, skip: skip, hooks_off?: hooks_off?}) do
    hooks = if hooks_off?, do: %{"disableAllHooks" => true}, else: %{}
    if skip == [], do: hooks, else: Map.put(hooks, "disabledMcpjsonServers", skip)
  end

  defp own_settings(_off), do: %{}

  defp put_unless_empty(map, _key, value) when value == %{}, do: map
  defp put_unless_empty(map, key, value), do: Map.put(map, key, value)

  # The launch turns the program's plan tool on, or it is on by itself.
  defp plan_tool?(%{harness: :claude} = version), do: builtin_tools?(version) and code_mode?()
  defp plan_tool?(%{harness: harness}), do: harness in [:codex, :grok]

  @doc """
  Whether Claude sessions run in Code Mode, where the model batches tool
  calls into one script: `config :ontic, :claude_code_mode`.
  """
  @spec code_mode?() :: boolean()
  def code_mode?, do: Ontic.Env.get(:claude_code_mode, false) == true

  @doc "No skills are suppressed by Ontic; returns `[]`."
  @spec hidden_skills() :: [String.t()]
  def hidden_skills, do: []

  @doc "No skill exclusion file is written."
  @spec skills_json(map()) :: String.t() | nil
  def skills_json(_settings \\ %{}), do: nil

  @doc "Atomically writes the Antigravity skills settings before launch."
  @spec write_skills_json(Path.t(), String.t()) :: :ok | {:error, File.posix()}
  def write_skills_json(path, json) do
    tmp = path <> "." <> Ecto.UUID.generate()

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, json, [:exclusive]),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, _} = error ->
        File.rm(tmp)
        error
    end
  end

  # Only Claude can run with its own tools off; the others would hold a
  # shell and file tools whatever the definition says.
  defp builtin_tools(:claude, _version), do: :ok

  defp builtin_tools(harness, version) do
    if builtin_tools?(version), do: :ok, else: {:error, {:builtin_tools_on, harness}}
  end

  defp builtin_tools?(version), do: Map.get(version, :builtin_tools, true) != false

  defp env(harness, version, session, profile) do
    base = agent_url()

    ontic =
      [
        {"ONTIC_SESSION", session.id},
        {"ONTIC_MCP_URL", base <> "/mcp"},
        {"ONTIC_MCP_TOKEN", session.token},
        {"ONTIC_GATE_URL", base <> "/gate"}
      ] ++
        mcpd_env(harness, version, session)

    if Profiles.clean_env?(harness) do
      gate =
        if harness == :codex do
          signed = HookPlan.token(session.id, Ontic.Sessions.McpToken.hash(session.token))
          [{"ONTIC_GATE_BIN", HookPlan.path()}, {"ONTIC_GATE_TOKEN", signed}]
        else
          []
        end

      ChildEnv.for_harness(harness, profile.home, ontic ++ gate)
      |> augment_env_path()
    else
      legacy_env(harness, profile, ontic)
    end
  end

  defp legacy_env(harness, profile, ontic) do
    home =
      case {Map.get(@homes, harness), profile.env_home} do
        {nil, _} -> []
        {_, nil} -> []
        {name, home} -> [{name, home}]
      end

    # Grok has no agent shim to scrub shell-env secrets, so Ontic drops them.
    unset =
      if harness == :grok,
        do: for(name <- Profiles.secret_env_names(), do: {name, false}),
        else: []

    reserved = MapSet.new(ontic ++ home, &elem(&1, 0))

    extra =
      profile.env
      |> Enum.reject(fn {k, _v} -> MapSet.member?(reserved, k) end)
      |> Enum.map(fn
        {"PATH", path} when is_binary(path) -> {"PATH", ChildEnv.strip_release_path(path)}
        other -> other
      end)

    nested = for name <- @agent_shell, not List.keymember?(extra, name, 0), do: {name, false}

    path_entry =
      if List.keymember?(extra, "PATH", 0) do
        []
      else
        base = System.get_env("PATH") || ""
        expanded = base |> ChildEnv.strip_release_path() |> augmented_path()
        if expanded != "", do: [{"PATH", expanded}], else: []
      end

    ChildEnv.scrub_exec_env(ontic ++ home ++ extra ++ path_entry ++ unset ++ nested)
  end

  defp augment_env_path([:clear | entries]) do
    updated =
      Enum.map(entries, fn
        {"PATH", path} when is_binary(path) ->
          {"PATH", path |> ChildEnv.strip_release_path() |> augmented_path()}

        other ->
          other
      end)

    [:clear | updated]
  end

  defp augment_env_path(entries), do: entries

  @doc false
  @spec augmented_path(String.t(), Path.t()) :: String.t()
  def augmented_path(base_path, home \\ Ontic.Paths.home()) when is_binary(base_path) do
    existing = String.split(base_path, ":", trim: true)

    preferred =
      [
        Path.join(home, ".asdf/shims"),
        Path.join(home, ".mise/shims"),
        Path.join(home, ".local/share/mise/shims"),
        Path.join(home, ".local/bin"),
        Path.join(home, ".orbstack/bin"),
        "/Applications/Docker.app/Contents/Resources/bin",
        Path.join(home, Ontic.Compat.HostDefaults.shim_dir()),
        "/opt/homebrew/bin",
        "/usr/local/bin"
      ]
      |> Enum.filter(&File.dir?/1)

    (preferred ++ existing)
    |> Enum.uniq()
    |> Enum.join(":")
  end

  defp mcpd_env(harness, version, session) when harness in [:claude, :codex] do
    mcpd = mcpd(session)

    for {name, value} <- [
          {"ONTIC_MCPD_TOKEN", if(harness == :claude, do: mcpd[:token])},
          {"ONTIC_MCPD_SESSION_TOKEN", mcpd[:session_token]}
        ],
        Ontic.Agents.Version.normalize_mounts(Map.get(version, :mcpd_mounts)) != [],
        is_binary(value),
        do: {name, value}
  end

  defp mcpd_env(_harness, _version, _session), do: []

  defp mcpd(session), do: Map.get(session, :mcpd) || %{}

  defp mcp_config(:claude, version, session, _cwd) do
    holds_token? = not Keyword.get(config(), :claude_mcp_env_expansion, true)
    bearer = if holds_token?, do: session.token, else: "${ONTIC_MCP_TOKEN}"
    mounts = Ontic.Agents.Version.normalize_mounts(Map.get(version, :mcpd_mounts))
    mcpd = mcpd(session)

    contents =
      Jason.encode!(%{
        "mcpServers" =>
          Ontic.Harness.Claude.mcp_servers(bearer, mounts, version.profile, %{
            token: mcp_value(mcpd[:token], "ONTIC_MCPD_TOKEN", holds_token?),
            session_token:
              mcp_value(mcpd[:session_token], "ONTIC_MCPD_SESSION_TOKEN", holds_token?)
          })
      })

    %{
      path: mcp_config_path(session.id),
      contents: contents,
      holds_token?: holds_token?
    }
  end

  defp mcp_config(_harness, _version, _session, _cwd), do: nil

  defp mcp_value(nil, _name, _inline?), do: nil
  defp mcp_value(value, _name, true), do: value
  defp mcp_value(_value, name, false), do: "$" <> "{" <> name <> "}"

  @doc """
  Where Claude's MCP config file for session `id` goes: the state root's
  mcp/ directory, outside every session's cwd (ontic.runtime.session).
  """
  @spec mcp_config_path(String.t()) :: Path.t()
  def mcp_config_path(id), do: Path.join([Ontic.Paths.state_dir(), "mcp", "ontic-mcp-#{id}.json"])

  @doc """
  Deletes the Claude MCP config file or the Antigravity hook a session row may have left, for a
  session that ends or restarts with no process to do it (Recovery, a
  harness switch, a failed launch), and the copy a release before this one
  wrote in the session's cwd. No file is fine.
  """
  @spec delete_mcp_config(%{id: String.t(), cwd: Path.t() | nil}) :: :ok
  def delete_mcp_config(%{id: id} = session) do
    _ = File.rm(mcp_config_path(id))
    Hook.delete(id)
    cwd = Map.get(session, :cwd)
    if is_binary(cwd), do: File.rm(Path.join(cwd, ".ontic-mcp-#{id}.json"))
    :ok
  end

  def delete_mcp_config(_session), do: :ok

  defp config, do: Ontic.Env.get(__MODULE__, [])
end
