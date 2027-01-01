defmodule Ontic.Runtime.LaunchTest do
  # Launch.build/3 per harness: pure, shims by absolute path, the ONTIC_*
  # env, profile homes from a tmp copy of the registries, cwd from the
  # session, no write fence and no bearer in argv.
  # async: false -- mutates OS env vars (AGENTIC_PROFILELESS, XDG_CONFIG_HOME, ONTIC_S1_PROFILE_BASE)
  use ExUnit.Case, async: false

  @moduletag :runtime

  import Ontic.ToolsHelpers, only: [put_env: 2]

  alias Ontic.Harness.{Antigravity, Codex, Grok}
  alias Ontic.Harness.ACP.Canary, as: AcpCanary
  alias Ontic.Mcpd.Keys
  alias Ontic.Paths
  alias Ontic.Runtime.{ChildEnv, Launch, Profiles}

  @shims "/Users/example/.local/bin"
  @grok "/opt/grok/bin/grok"
  @token "tok-7f3a9c"

  setup do
    restore_system_env(
      ~w(AGENTIC_PROFILELESS XDG_CONFIG_HOME CLAUDE_CONFIG_DIR CODEX_HOME ONTIC_S1_PROFILE_BASE)
    )

    System.put_env("AGENTIC_PROFILELESS", "0")
    root = Ontic.TestTmp.dir!("launch")
    registry = Path.join(root, "registry")

    for {harness, names} <- [
          claude: ~w(work k3 personal),
          codex: ~w(work team),
          grok: ~w(personal)
        ] do
      profiles = Map.new(names, &{&1, %{"config_dir" => "/tmp/reg/#{harness}-#{&1}"}})
      path = Path.join([registry, "#{harness}-profiles", "config.json"])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, Jason.encode!(%{"profiles" => profiles}))
    end

    names = Path.join(root, "names")
    File.write!(names, "OPENAI_API_KEY\tzsh\topenai\nSLACK_BOT_TOKEN\tzsh\tslack\n")

    put_env(Launch, shim_dir: @shims, grok: @grok)
    put_env(Ontic.Runtime.Profiles, root: registry, secret_names: names)
    %{registry: registry, root: root}
  end

  defp restore_system_env(names) do
    before = Enum.map(names, &{&1, System.get_env(&1)})

    on_exit(fn ->
      for {name, value} <- before do
        if value == nil, do: System.delete_env(name), else: System.put_env(name, value)
      end
    end)
  end

  @tag spec: "ontic.runtime.session.req.launch_env"
  @tag spec: "ontic.harness.claude.req.argv"
  @tag spec: "ontic.harness.codex.launch_profile"
  test "native defaults use the inherited home for history without injecting a home", %{
    root: root
  } do
    System.put_env("AGENTIC_PROFILELESS", "1")

    for {harness, var, dir} <- [
          {:claude, "CLAUDE_CONFIG_DIR", ".claude"},
          {:codex, "CODEX_HOME", ".codex"}
        ] do
      default_home = Path.join(Paths.home(), dir)
      System.delete_env(var)
      assert {:ok, %{home: ^default_home, env_home: nil}} = Profiles.fetch(harness, "default")
      System.put_env(var, "")
      assert {:ok, %{home: ^default_home, env_home: nil}} = Profiles.fetch(harness, "default")

      assert Profiles.list(harness) == ["default"]

      assert {:error, {:unknown_profile, ^harness, "work"}} =
               Profiles.fetch(harness, "work")

      bench_home = Path.join(root, dir)
      System.put_env(var, bench_home)
      assert {:ok, launch} = Launch.build(version(harness, "default"), session(), project())
      assert launch.profile_home == bench_home
      refute List.keymember?(launch.env, var, 0)
    end
  end

  defp version(harness, profile \\ "work"),
    do: %{harness: harness, model: "m-1", profile: profile, instructions: "Be brief."}

  defp session(kind \\ :chat, extra \\ %{}),
    do: Map.merge(%{id: "s-1", kind: kind, token: @token}, extra)

  defp project(slug \\ "triage"), do: %Ontic.Projects.Project{slug: slug}

  @tag spec: "ontic.runtime.session.req.launch_cwd_and_fences"
  @tag spec: "ontic.harness.codex.write_fence"
  test "starter registry Codex requires the trusted hook and workspace sandbox on start and resume" do
    put_env(Ontic.Instances.Config, seed_set: :starter, enabled_harnesses: [:codex])
    put_env(Ontic.Runtime.Executables, codex: "/bin/sh")
    version = version(:codex, "team")

    for resume <- [nil, "existing"] do
      assert {:ok, launch} =
               Launch.build(version, session(:chat, %{resume_id: resume}), project())

      assert launch.permission == :ask
      assert [:clear | env] = launch.env
      assert {"CODEX_HOME", "/tmp/reg/codex-team"} in env
      assert {"HOME", System.user_home!()} in env
      assert {"ONTIC_GATE_TOKEN", <<_, _::binary>>} = List.keyfind(env, "ONTIC_GATE_TOKEN", 0)
      assert ~s(sandbox_mode="workspace-write") in launch.argv
      refute ~s(sandbox_mode="danger-full-access") in launch.argv
      # No project's settings can turn the hook off (Codex 0.179.0 lets them otherwise).
      assert ["-c", "features.hooks=true"] in Enum.chunk_every(launch.argv, 2, 1)

      {[init], state} = Codex.handshake(launch)

      assert %{
               "sandbox" => "workspace-write",
               "approvalPolicy" => "on-request",
               "approvalsReviewer" => "user"
             } = Codex.thread_params(state)

      reply = fn request, result ->
        Jason.encode!(%{id: Jason.decode!(request)["id"], result: result})
      end

      {[], [_, account], state} =
        Codex.handle_line(reply.(init, %{userAgent: "ontic/0.177.1"}), state)

      {[], [hooks], state} =
        Codex.handle_line(reply.(account, %{account: %{type: "chatgpt"}}), state)

      assert %{"method" => "hooks/list"} = Jason.decode!(hooks)
      assert {_, [], %{phase: :failed}} = Codex.handle_line(reply.(hooks, %{data: []}), state)

      hook = %{
        eventName: "preToolUse",
        enabled: true,
        trustStatus: "trusted",
        source: "sessionFlags",
        currentHash: "sha256:443b5df3467da80d39b3f80f3e4d561e4c8b6bee5a2e104de413eafc73fb14a5",
        command: ~s(exec "$ONTIC_GATE_BIN")
      }

      {[], [thread], state} =
        Codex.handle_line(reply.(hooks, %{data: [%{errors: [], hooks: [hook]}]}), state)

      assert Jason.decode!(thread)["method"] ==
               if(resume, do: "thread/resume", else: "thread/start")

      unsafe = %{cwd: launch.cwd, thread: %{id: "existing"}, sandbox: %{type: "dangerFullAccess"}}
      assert {_, [], %{phase: :failed}} = Codex.handle_line(reply.(thread, unsafe), state)
    end

    assert {:ok, %{mcpd_mounts: ["external"]}} =
             Launch.build(Map.put(version, :mcpd_mounts, ["external"]), session(), project())
  end

  @tag spec: "ontic.runtime.session.req.launch_cwd_and_fences"
  @tag spec: "ontic.harness.codex.write_fence"
  test "starter Codex runs free without its sandbox, and a live pick moves the next turn" do
    put_env(Ontic.Instances.Config, seed_set: :starter, enabled_harnesses: [:codex])
    put_env(Ontic.Runtime.Executables, codex: "/bin/sh")
    version = Map.put(version(:codex, "team"), :permission, :run_free)
    assert {:ok, launch} = Launch.build(version, session(), project())
    assert ~s(sandbox_mode="danger-full-access") in launch.argv
    # Codex exits at once when its settings say "untrusted".
    assert ~s(approval_policy="on-request") in launch.argv
    {_, free} = Codex.handshake(launch)

    assert %{"sandbox" => "danger-full-access", "approvalPolicy" => "untrusted"} =
             Codex.thread_params(free)

    prompt = %{message_id: "m", text: "go", context: nil}

    assert %{"sandboxPolicy" => %{"type" => "dangerFullAccess"}, "approvalPolicy" => "untrusted"} =
             Codex.turn_params(prompt, free)

    {:write, [], ask} = Codex.command({:permission_mode, :ask}, free)

    assert %{"sandboxPolicy" => %{"type" => "workspaceWrite"}, "approvalPolicy" => "on-request"} =
             Codex.turn_params(prompt, ask)
  end

  defp listing(dir),
    do: dir |> Path.join("**") |> Path.wildcard() |> Enum.map(&{&1, File.stat!(&1).mtime})

  @tag spec: "ontic.runtime.session.req.launch_executable"
  @tag spec: "ontic.runtime.session.scenario.shims_by_absolute_path"
  test "each harness runs its shim by absolute path, never cl or gx, and build is pure", ctx do
    before = {listing(ctx.root), listing(Paths.state_dir())}

    cases = [
      {version(:claude), "#{@shims}/claude"},
      {version(:codex), "#{@shims}/codex"},
      {version(:antigravity, "personal"), "#{@shims}/agy"},
      {version(:grok, "personal"), @grok}
    ]

    for {version, executable} <- cases do
      {:ok, first} = Launch.build(version, session(), project())
      {:ok, second} = Launch.build(version, session(), project())
      assert first == second
      assert first.executable == executable
      assert Path.type(first.executable) == :absolute
      refute Path.basename(first.executable) in ["cl", "gx"]
    end

    assert {listing(ctx.root), listing(Paths.state_dir())} == before
  end

  @tag spec: "ontic.artifacts.exoterm_mount"
  test "a harness with no artifacts of its own mounts Exoterm when mcpd serves it" do
    host = fn mounts, off? ->
      %{
        mcpd_off?: off?,
        mounts: for({name, profiles} <- mounts, do: %{name: name, profiles: profiles})
      }
    end

    served = host.([{"slack", nil}, {"exoterm-artifacts", nil}], false)
    mounts = fn version, kind, host -> Launch.with_exoterm(version, kind, host).mcpd_mounts end

    for harness <- [:codex, :antigravity, :grok] do
      version = Map.put(version(harness), :mcpd_mounts, ["slack"])
      assert mounts.(version, :chat, served) == ["slack", "exoterm-artifacts"]
      assert mounts.(version, :worker, served) == ["slack", "exoterm-artifacts"]

      # Not on this machine, switched off, fenced to another profile, or a
      # run with its own set of tools.
      assert mounts.(version, :chat, host.([{"slack", nil}], false)) == ["slack"]
      assert mounts.(version, :chat, host.([{"exoterm-artifacts", nil}], true)) == ["slack"]
      fenced = host.([{"exoterm-artifacts", ["claude-work"]}], false)
      assert mounts.(version, :chat, fenced) == ["slack"]
      # A fence names the profile mcpd sees, which is not always the version's.
      for profile <- [version.profile, nil] do
        version = %{version | profile: profile}
        seen = Ontic.Mcpd.Keys.profile_header(harness, profile)
        mine = host.([{"exoterm-artifacts", [seen]}], false)
        assert mounts.(version, :chat, mine) == ["slack", "exoterm-artifacts"]
      end

      assert mounts.(version, :eval, served) == ["slack"]
      off = Map.put(version, :builtin_tools, false)
      assert mounts.(off, :chat, served) == ["slack"]

      named = %{version | mcpd_mounts: ["Exoterm-Artifacts"]}
      assert mounts.(named, :chat, served) == ["Exoterm-Artifacts"]
    end

    antigravity = %{Map.put(version(:antigravity), :mcpd_mounts, []) | profile: "personal"}
    fenced = host.([{"exoterm-artifacts", ["antigravity-default"]}], false)
    assert mounts.(antigravity, :chat, fenced) == ["exoterm-artifacts"]

    claude = Map.put(version(:claude), :mcpd_mounts, ["slack"])
    assert mounts.(claude, :chat, served) == ["slack"]

    {:ok, launch} =
      version(:codex)
      |> Map.put(:mcpd_mounts, [])
      |> Launch.with_exoterm(:chat, served)
      |> Launch.build(session(), project())

    assert "exoterm-artifacts" in launch.mcpd_mounts
    assert launch.instructions =~ "mcp__exoterm_artifacts__artifact_publish"
  end

  @tag spec: "ontic.runtime.session.req.launch_env"
  @tag spec: "ontic.runtime.session.scenario.env_for_claude_work"
  test "the env carries the ONTIC_* variables on the agent endpoint and the profile home", ctx do
    put_env(OnticWeb.AgentEndpoint, http: [ip: {127, 0, 0, 1}, port: 4849])
    registry = listing(ctx.registry)

    {:ok, launch} = Launch.build(version(:claude), session(), project())
    env = Map.new(launch.env)

    assert env["ONTIC_SESSION"] == "s-1"
    assert env["ONTIC_MCP_URL"] == "http://127.0.0.1:4849/mcp"
    assert env["ONTIC_GATE_URL"] == "http://127.0.0.1:4849/gate"
    assert env["ONTIC_MCP_TOKEN"] == @token
    assert env["CLAUDE_CONFIG_DIR"] == "/tmp/reg/claude-work"
    refute Enum.any?(Map.values(env), &(is_binary(&1) and &1 =~ "4848"))
    assert listing(ctx.registry) == registry

    assert Profiles.fetch(:claude, "work") ==
             {:ok, %{home: "/tmp/reg/claude-work", env_home: "/tmp/reg/claude-work", env: []}}

    assert Profiles.fetch(:antigravity, "personal") == {:ok, %{home: nil, env_home: nil, env: []}}
    assert {:error, {:unknown_profile, :claude, "nobody"}} = Profiles.fetch(:claude, "nobody")

    {:ok, codex} = Launch.build(version(:codex, "team"), session(), project())
    assert Map.new(codex.env)["CODEX_HOME"] == "/tmp/reg/codex-team"
    {:ok, grok} = Launch.build(version(:grok, "personal"), session(), project())
    assert Map.new(grok.env)["GROK_HOME"] == "/tmp/reg/grok-personal"
  end

  @tag spec: "ontic.runtime.session.req.launch_env"
  @tag spec: "ontic.runtime.session.scenario.grok_unsets_secret_names"
  test "Grok's env unsets every secret-env name; Claude's leaves the scrub to its shim" do
    {:ok, grok} = Launch.build(version(:grok, "personal"), session(), project())
    {:ok, claude} = Launch.build(version(:claude), session(), project())

    assert Profiles.secret_env_names() == ["OPENAI_API_KEY", "SLACK_BOT_TOKEN"]
    assert {"OPENAI_API_KEY", false} in grok.env
    assert {"SLACK_BOT_TOKEN", false} in grok.env
    refute Enum.any?(claude.env, fn {name, _} -> name in ~w(OPENAI_API_KEY SLACK_BOT_TOKEN) end)
  end

  @tag spec: "ontic.runtime.own_servers.off_is_today"
  @tag spec: "ontic.runtime.own_servers.claude_start"
  test "Claude's start command is the same with its own servers off, and lets them in when they are on" do
    build = fn own ->
      {:ok, launch} =
        Launch.build(version(:claude), session(:chat, %{own_servers: own}), project())

      launch
    end

    {:ok, before} = Launch.build(version(:claude), session(), project())
    config = before.mcp_config.path

    code_mode = [
      "--settings",
      ~s({"env":{"CLAUDE_CODE_ENABLE_TASKS":"0","CLAUDE_CODE_ENABLE_TODO_TOOLS":"1","CLAUDE_CODE_EXPERIMENTAL_CODE_MODE":"1"}})
    ]

    head = ["--model", "m-1", "--mcp-config", config]
    assert before.argv == head ++ ["--strict-mcp-config"] ++ code_mode
    assert build.(nil) == before

    kept_out = %{on?: false, skip: [], hooks_off?: false, note: "Off."}
    assert build.(kept_out).argv == before.argv

    on = %{on?: true, skip: [], hooks_off?: false, note: nil}
    assert build.(on).argv == head ++ code_mode
    assert build.(on).mcp_config == before.mcp_config

    argv = build.(%{on | skip: ["notes"], hooks_off?: true}).argv
    assert ["--settings", settings] = Enum.take(argv, -2)

    assert %{"disableAllHooks" => true, "disabledMcpjsonServers" => ["notes"]} =
             Jason.decode!(settings)
  end

  @tag spec: "ontic.runtime.own_servers.off_is_today"
  test "Codex's launch is the same whatever its switch says, until Codex was asked" do
    build = fn extra ->
      {:ok, launch} = Launch.build(version(:codex), session(:chat, extra), project())
      launch
    end

    before = build.(%{})
    assert build.(%{own_servers: nil}) == before
    plan = Ontic.OwnServers.Codex.plan()
    assert build.(%{own_servers: plan}) == %{before | own_servers: plan}
    assert Codex.argv(%{before | own_servers: %{on?: false, note: "Off."}}) == Codex.argv(before)
  end

  @tag spec: "ontic.runtime.session.req.launch_cwd_and_fences"
  @tag spec: "ontic.runtime.session.scenario.cwd_without_fence"
  test "the cwd comes from the session, and no harness runs inside a write fence" do
    {:ok, pm} = Launch.build(version(:claude), session(), project("triage"))
    {:ok, chief} = Launch.build(version(:claude, "personal"), session(), nil)

    {:ok, codex} =
      Launch.build(version(:codex), session(:worker, %{worktree: "/tmp/o/wt/tri-42"}), project())

    {:ok, claude_worker} =
      Launch.build(version(:claude), session(:worker, %{worktree: "/tmp/o/wt/tri-50"}), project())

    {:ok, agy} =
      Launch.build(
        version(:antigravity, "personal"),
        session(:worker, %{worktree: "/tmp/o/wt/tri-51"}),
        project()
      )

    assert pm.cwd == Path.join([Paths.state_dir(), "projects", "triage"])
    assert Path.basename(chief.cwd) == "chief"
    assert codex.cwd == "/tmp/o/wt/tri-42"
    assert ~s(sandbox_mode="danger-full-access") in codex.argv
    refute Enum.any?(codex.argv, &(&1 =~ "writable_roots" or &1 =~ "workspace-write"))
    refute Enum.any?(claude_worker.argv, &(&1 =~ "sandbox"))
    refute "--sandbox" in agy.argv

    assert {:error, :no_worktree} = Launch.build(version(:codex), session(:worker), project())
  end

  @tag spec: "ontic.runtime.session.req.token_never_exposed"
  @tag spec: "ontic.visibility.launch_secrets_unlogged"
  @tag spec: "ontic.visibility.scn.no_token_in_argv"
  test "no argv of the four harnesses carries the bearer; each env does" do
    for {harness, profile} <- [
          claude: "work",
          codex: "work",
          antigravity: "personal",
          grok: "personal"
        ] do
      {:ok, launch} = Launch.build(version(harness, profile), session(), project())
      refute Enum.any?([launch.executable | launch.argv], &(&1 =~ @token))
      assert {"ONTIC_MCP_TOKEN", @token} in launch.env
      refute inspect(launch) =~ @token
      refute inspect(launch) =~ "/tmp/reg"
    end
  end

  @tag spec: "ontic.harness.claude.req.mcp_config_file"
  @tag spec: "ontic.visibility.claude_mcp_config_private"
  @tag spec: "ontic.runtime.session.req.token_never_exposed"
  test "mcpd's client token rides in the env and holds_token? says when the file holds one",
       ctx do
    mounted = Map.put(version(:claude), :mcpd_mounts, ["slack"])
    mcpd = %{token: "mcpd-client-9q2", session_token: Ecto.UUID.generate()}
    before = listing(ctx.root)

    {:ok, launch} = Launch.build(mounted, session(:chat, %{mcpd: mcpd}), project())
    assert listing(ctx.root) == before
    slack = Jason.decode!(launch.mcp_config.contents)["mcpServers"]["slack"]
    assert slack["headers"]["X-Mcpd-Token"] == "${ONTIC_MCPD_TOKEN}"
    refute Map.has_key?(slack, "headersHelper")
    assert {"ONTIC_MCPD_TOKEN", "mcpd-client-9q2"} in launch.env
    refute launch.mcp_config.contents =~ "mcpd-client-9q2"
    refute launch.mcp_config.holds_token?
    refute inspect(launch) =~ "mcpd-client-9q2"

    put_env(Launch, shim_dir: @shims, claude_mcp_env_expansion: false)
    {:ok, inline} = Launch.build(mounted, session(:chat, %{mcpd: mcpd}), project())
    assert inline.mcp_config.contents =~ "mcpd-client-9q2"
    assert inline.mcp_config.contents =~ mcpd.session_token
    assert inline.mcp_config.holds_token?

    {:ok, bare} = Launch.build(mounted, session(), project())
    bare_slack = Jason.decode!(bare.mcp_config.contents)["mcpServers"]["slack"]
    refute Map.has_key?(bare_slack["headers"], "X-Mcpd-Token")
    refute Map.has_key?(bare_slack, "headersHelper")
    refute Enum.any?(bare.env, &(elem(&1, 0) == "ONTIC_MCPD_TOKEN"))
  end

  @tag spec: "ontic.runtime.session.req.launch_env"
  @tag spec: "ontic.harness.claude.req.mcp_config_file"
  @tag spec: "ontic.harness.codex.mcp_only_ontic"
  @tag spec: "ontic.harness.acp.req.same_agent_any_harness"
  test "each harness sends the signed profile on profiled and profileless hosts", %{root: root} do
    opts = [dir: root]
    key = Ecto.UUID.generate()
    File.write!(Keys.key_path(opts), key)

    for profileless <- ["0", "1"],
        {harness, profile, expected} <- [
          {:claude, "work", "claude-work"},
          {:codex, "team", "codex-team"},
          {:antigravity, "personal", "antigravity-default"},
          {:grok, "personal", "grok-personal"}
        ] do
      System.put_env("AGENTIC_PROFILELESS", profileless)

      {profile, expected} =
        if profileless == "1" and harness in [:claude, :codex],
          do: {"default", "#{harness}-default"},
          else: {profile, expected}

      mounted = Map.put(version(harness, profile), :mcpd_mounts, ["slack"])
      claims = %{"p" => Keys.profile_header(harness, profile)}
      {:ok, session_token} = Keys.session_token(claims, opts)
      [_, payload, _] = String.split(session_token, ".")

      assert %{"p" => ^expected} =
               payload |> Base.url_decode64!(padding: false) |> Jason.decode!()

      {:ok, launch} =
        Launch.build(mounted, session(:chat, %{mcpd: %{session_token: session_token}}), project())

      refute inspect(launch) =~ session_token

      case harness do
        :claude ->
          entry = Jason.decode!(launch.mcp_config.contents)["mcpServers"]["slack"]
          assert entry["headers"]["X-Mcpd-Profile"] == expected
          assert entry["headers"]["X-Mcpd-Ontic-Session"] == "${ONTIC_MCPD_SESSION_TOKEN}"
          refute Map.has_key?(entry, "headersHelper")
          refute launch.mcp_config.contents =~ session_token
          assert {"ONTIC_MCPD_SESSION_TOKEN", session_token} in launch.env

        :codex ->
          argv = Codex.argv(%{launch | codex_mcp_plan: %{http: ["slack"], disabled: []}})
          assert ~s(mcp_servers.slack.http_headers.X-Mcpd-Profile="#{expected}") in argv
          assert ~s(mcp_servers.slack.http_headers_helper="echo {}") in argv

          assert ~s(mcp_servers.slack.env_http_headers.X-Mcpd-Ontic-Session="ONTIC_MCPD_SESSION_TOKEN") in argv

          refute Enum.any?(argv, &String.contains?(&1, session_token))
          assert {"ONTIC_MCPD_SESSION_TOKEN", session_token} in launch.env

        harness when harness in [:antigravity, :grok] ->
          module = if harness == :antigravity, do: Antigravity, else: Grok
          {_lines, state} = module.handshake(launch)

          for open <- [:new, :resume, :load] do
            %{"mcpServers" => [_, mount]} = module.open_params(open, state)
            headers = Map.new(mount["headers"], &{&1["name"], &1["value"]})
            assert headers["X-Mcpd-Profile"] == expected
            assert headers["X-Mcpd-Ontic-Session"] == session_token
          end

          refute List.keymember?(launch.env, "ONTIC_MCPD_SESSION_TOKEN", 0)
      end
    end
  end

  @tag spec: "ontic.runtime.session.req.launch_builtin_tools_off"
  @tag spec: "ontic.runtime.session.scenario.extractor_without_builtin_tools"
  test "built-in tools off launches Claude with --tools '' and refuses Codex, Antigravity and Grok" do
    extractor =
      Ontic.Agents.Seeds.definitions(nil) |> Enum.find(&(&1.slug == "backfill-extractor"))

    assert extractor.builtin_tools == false
    {:ok, launch} = Launch.build(extractor, session(:extractor), project())
    argv = Ontic.Harness.Claude.argv(launch)
    at = Enum.find_index(argv, &(&1 == "--tools"))
    assert Enum.at(argv, at + 1) == ""
    assert "--strict-mcp-config" in argv

    {:ok, chat} = Launch.build(version(:claude), session(), project())
    refute "--tools" in Ontic.Harness.Claude.argv(chat)

    for {harness, profile} <- [codex: "work", antigravity: "personal", grok: "personal"] do
      off = Map.put(version(harness, profile), :builtin_tools, false)

      assert Launch.build(off, session(:extractor), project()) ==
               {:error, {:builtin_tools_on, harness}}

      assert {:ok, _} = Launch.build(version(harness, profile), session(), project())
    end
  end

  @tag spec: "ontic.runtime.session.req.launch_env"
  test "every harness launch and canary clears inherited OTP release env vars and release PATH dirs without clobbering safe env",
       %{root: root} do
    release_root = Path.join(root, "ontic-release")
    erts_bin = Path.join(release_root, "erts-16.2/bin")
    rel_bin = Path.join(release_root, "bin")
    user_bin = Path.join(root, "user-bin")
    Enum.each([erts_bin, rel_bin, user_bin], &File.mkdir_p!/1)

    release_vars = %{
      "ROOTDIR" => release_root,
      "BINDIR" => erts_bin,
      "EMU" => "beam",
      "PROGNAME" => "erl",
      "PHX_SERVER" => "true",
      "RELEASE_ROOT" => release_root,
      "RELEASE_NAME" => "ontic",
      "RELEASE_VSN" => "d4f371339",
      "RELEASE_NODE" => "ontic@127.0.0.1",
      "RELEASE_COOKIE" => "cookie",
      "RELEASE_DISTRIBUTION" => "none",
      "RELEASE_TMP" => Path.join(root, "tmp"),
      "RELEASE_SYS_CONFIG" => Path.join(release_root, "releases/d4f371339/sys"),
      "RELEASE_BOOT_SCRIPT" => "start",
      "RELEASE_BOOT_SCRIPT_CLEAN" => "start_clean",
      "RELEASE_PROG" => "ontic",
      "RELEASE_MODE" => "embedded",
      "RELEASE_EXTRA_CUSTOM" => "custom-1",
      "ERL_FLAGS" => "-bad",
      "ERL_AFLAGS" => "-kernel shell_history enabled",
      "ERL_ZFLAGS" => "+S 2:2",
      "ERL_LIBS" => Path.join(release_root, "lib"),
      "ERL_EPMD_PORT" => "4369",
      "MIX_ENV" => "prod",
      "MIX_TARGET" => "host",
      "MIX_BUILD_PATH" => Path.join(root, "_build"),
      "MIX_DEPS_PATH" => Path.join(root, "deps"),
      "MIX_HOME" => Path.join(root, ".mix"),
      "ELIXIR_ERL_OPTIONS" => "+fnu",
      "HEART_COMMAND" => "ontic start"
    }

    keep_var = "ONTIC_TEST_KEEP_SAFE_VAR"
    restore_system_env(["PATH", keep_var | Map.keys(release_vars)])

    Enum.each(release_vars, fn {k, v} -> System.put_env(k, v) end)
    System.put_env(keep_var, "preserve-me")
    System.put_env("PATH", "#{erts_bin}:#{rel_bin}:#{user_bin}:/usr/bin:/bin")

    # 1. Every session harness launch (claude, codex, antigravity, grok) unsets
    #    every inherited OTP release env var and removes release bin dirs from PATH.
    for {harness, profile} <- [
          claude: "work",
          codex: "work",
          antigravity: "personal",
          grok: "personal"
        ] do
      {:ok, launch} = Launch.build(version(harness, profile), session(), project())

      for key <- Map.keys(release_vars) do
        assert {key, false} in launch.env,
               "expected #{harness} launch.env to unset #{key}"
      end

      {"PATH", launch_path} = List.keyfind(launch.env, "PATH", 0)
      path_dirs = String.split(launch_path, ":", trim: true)
      refute erts_bin in path_dirs
      refute rel_bin in path_dirs
      assert user_bin in path_dirs
      assert "/usr/bin" in path_dirs
      refute List.keymember?(launch.env, keep_var, 0)
    end

    # 2. Profiles.process_env/2 clears OTP release env vars for Claude & Codex probes.
    for harness <- [:claude, :codex] do
      {:ok, prof} = Profiles.fetch(harness, "work")
      proc_env = Profiles.process_env(harness, prof)

      for key <-
            ~w(ROOTDIR BINDIR RELEASE_ROOT RELEASE_EXTRA_CUSTOM ERL_FLAGS MIX_ENV ELIXIR_ERL_OPTIONS) do
        assert {key, false} in proc_env
      end
    end

    # 3. Real subprocess spawned via :exec with launch.env inherits host vars
    #    present at BEAM boot (like HOME) and clean PATH, and sees ZERO OTP
    #    release env vars.
    {:ok, claude_launch} = Launch.build(version(:claude), session(), project())

    exec_check = ~S"""
    if env | grep -Eq '^(ROOTDIR=|BINDIR=|EMU=|PROGNAME=|PHX_SERVER=|RELEASE_|ERL_|MIX_|ELIXIR_|HEART_)'; then
      env | grep -E '^(ROOTDIR=|BINDIR=|EMU=|PROGNAME=|PHX_SERVER=|RELEASE_|ERL_|MIX_|ELIXIR_|HEART_)'
      exit 1
    fi
    printf '%s|%s|%s' "$HOME" "$ONTIC_SESSION" "$PATH"
    """

    assert {:ok, out} =
             :exec.run(["/bin/sh", "-c", exec_check], [
               :sync,
               :stdout,
               :stderr,
               {:env, claude_launch.env}
             ])

    stdout = out |> Keyword.get(:stdout, []) |> IO.iodata_to_binary()
    [child_home, child_session, child_path] = String.split(stdout, "|", parts: 3)
    assert child_home == System.get_env("HOME")
    assert child_session == "s-1"
    refute String.contains?(child_path, erts_bin)
    refute String.contains?(child_path, rel_bin)
    assert String.contains?(child_path, user_bin)

    # 4. System.cmd (:cmd -> {binary, nil}) and Port.open (:port -> {charlist, false})
    #    unset helpers actually clear inherited release vars in real subprocesses
    #    while preserving intentional non-release vars.
    check = ~S"""
    if env | grep -Eq '^(ROOTDIR=|BINDIR=|EMU=|PROGNAME=|PHX_SERVER=|RELEASE_|ERL_|MIX_|ELIXIR_|HEART_)'; then
      env | grep -E '^(ROOTDIR=|BINDIR=|EMU=|PROGNAME=|PHX_SERVER=|RELEASE_|ERL_|MIX_|ELIXIR_|HEART_)'
      exit 1
    fi
    printf '%s|%s' "$ONTIC_TEST_KEEP_SAFE_VAR" "$PATH"
    """

    cmd_unset = ChildEnv.unset_release_env(:cmd)
    assert {"ROOTDIR", nil} in cmd_unset
    assert {"MIX_ENV", nil} in cmd_unset
    assert {"RELEASE_EXTRA_CUSTOM", nil} in cmd_unset

    {cmd_out, 0} = System.cmd("/bin/sh", ["-c", check], env: cmd_unset)
    assert String.starts_with?(cmd_out, "preserve-me|")

    port_unset = ChildEnv.unset_release_env(:port)
    assert {~c"ROOTDIR", false} in port_unset
    assert {~c"MIX_ENV", false} in port_unset
    assert {~c"RELEASE_EXTRA_CUSTOM", false} in port_unset

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        args: ["-c", check],
        env: port_unset
      ])

    {port_out, port_status} = collect_port(port, [])
    assert port_status == 0
    assert String.starts_with?(port_out, "preserve-me|")

    # 5. ACP canary probe clears inherited OTP release env vars from its child.
    probe_script = Path.join(root, "fake-acp-env-check.sh")

    File.write!(probe_script, """
    #!/bin/sh
    if env | grep -Eq '^(ROOTDIR=|BINDIR=|EMU=|PROGNAME=|PHX_SERVER=|RELEASE_|ERL_|MIX_|ELIXIR_|HEART_)'; then
      exit 1
    fi
    IFS= read -r _line
    printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentInfo":{"version":"1.0.0"},"agentCapabilities":{}}}\\n'
    """)

    File.chmod!(probe_script, 0o755)

    assert %{status: :match, version: "1.0.0"} =
             AcpCanary.run(:antigravity,
               executable: probe_script,
               recording: %{"protocolVersion" => 1, "agentCapabilities" => %{}}
             )
  end

  @tag spec: "ontic.runtime.session.req.launch_env"
  test "augmented_path prepends user shims and OrbStack/Docker bins before /opt/homebrew/bin and /usr/bin, deduplicated",
       %{root: root} do
    home = Path.join(root, "home")
    asdf = Path.join(home, ".asdf/shims")
    mise = Path.join(home, ".mise/shims")
    mise_data = Path.join(home, ".local/share/mise/shims")
    local = Path.join(home, ".local/bin")
    orb = Path.join(home, ".orbstack/bin")

    for dir <- [asdf, mise, mise_data, local, orb], do: File.mkdir_p!(dir)

    result =
      Launch.augmented_path("/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin", home)
      |> String.split(":", trim: true)

    assert Enum.uniq(result) == result
    idx = fn dir -> Enum.find_index(result, &(&1 == dir)) end

    assert idx.(asdf) < idx.(mise)
    assert idx.(mise) < idx.(mise_data)
    assert idx.(mise_data) < idx.(local)
    assert idx.(local) < idx.(orb)
    assert idx.(orb) < idx.("/usr/bin")

    if File.dir?("/opt/homebrew/bin") do
      assert idx.(orb) < idx.("/opt/homebrew/bin")
      assert idx.("/opt/homebrew/bin") < idx.("/usr/bin")
    end
  end

  @tag spec: "ontic.workers.worktree_made_by_wt_or_git"
  test "Worktrees.run whitelist-passes safe host runtime env vars without leaking secret tokens",
       %{
         root: root
       } do
    safe_vars = %{
      "DOCKER_HOST" => "unix:///tmp/orb.sock",
      "DOCKER_CONTEXT" => "orbstack",
      "DOCKER_CONFIG" => "/tmp/docker-cfg",
      "AWS_PROFILE" => "mfa",
      "AWS_CONFIG_FILE" => "/tmp/aws-config",
      "AWS_SHARED_CREDENTIALS_FILE" => "/tmp/aws-creds",
      "ASDF_DATA_DIR" => "/tmp/asdf",
      "ASDF_DIR" => "/tmp/asdf-dir",
      "MISE_DATA_DIR" => "/tmp/mise",
      "MISE_CONFIG_DIR" => "/tmp/mise-cfg",
      "OP_ACCOUNT" => "work",
      "XDG_CONFIG_HOME" => "/tmp/xdg-cfg",
      "XDG_CACHE_HOME" => "/tmp/xdg-cache",
      "XDG_DATA_DIR" => "/tmp/not-whitelisted",
      "XDG_DATA_HOME" => "/tmp/xdg-data",
      "XDG_STATE_HOME" => "/tmp/xdg-state",
      "SSL_CERT_FILE" => "/tmp/ca.pem",
      "NODE_EXTRA_CA_CERTS" => "/tmp/node-ca.pem",
      "NO_PROXY" => "localhost,127.0.0.1"
    }

    secret_vars = %{
      "AWS_SECRET_ACCESS_KEY" => "super-secret-aws",
      "OP_SERVICE_ACCOUNT_TOKEN" => "super-secret-op",
      "OPENAI_API_KEY" => "sk-secret"
    }

    restore_system_env(Map.keys(safe_vars) ++ Map.keys(secret_vars))
    Enum.each(safe_vars, fn {k, v} -> System.put_env(k, v) end)
    Enum.each(secret_vars, fn {k, v} -> System.put_env(k, v) end)

    put_env(Ontic.Worktrees, env: [{"HOME", root}])

    script = ~S"""
    printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s' \
      "$DOCKER_HOST" "$DOCKER_CONTEXT" "$DOCKER_CONFIG" \
      "$AWS_PROFILE" "$AWS_CONFIG_FILE" "$AWS_SHARED_CREDENTIALS_FILE" \
      "$ASDF_DATA_DIR" "$ASDF_DIR" "$MISE_DATA_DIR" "$MISE_CONFIG_DIR" \
      "$OP_ACCOUNT" "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" \
      "$SSL_CERT_FILE" "$NODE_EXTRA_CA_CERTS" "$NO_PROXY" \
      "${AWS_SECRET_ACCESS_KEY:-}${OP_SERVICE_ACCOUNT_TOKEN:-}${OPENAI_API_KEY:-}"
    """

    assert {:ok, out} = Ontic.Worktrees.run("env-probe", "sh", ["-c", script], root)

    assert out ==
             Enum.join(
               [
                 "unix:///tmp/orb.sock",
                 "orbstack",
                 "/tmp/docker-cfg",
                 "mfa",
                 "/tmp/aws-config",
                 "/tmp/aws-creds",
                 "/tmp/asdf",
                 "/tmp/asdf-dir",
                 "/tmp/mise",
                 "/tmp/mise-cfg",
                 "work",
                 "/tmp/xdg-cfg",
                 "/tmp/xdg-cache",
                 "/tmp/xdg-data",
                 "/tmp/xdg-state",
                 "/tmp/ca.pem",
                 "/tmp/node-ca.pem",
                 "localhost,127.0.0.1",
                 ""
               ],
               "|"
             )
  end

  defp collect_port(port, acc) do
    receive do
      {^port, {:data, data}} -> collect_port(port, [acc, data])
      {^port, {:exit_status, status}} -> {IO.iodata_to_binary(acc), status}
    after
      5_000 -> flunk("timed out waiting for Port.open child")
    end
  end
end
