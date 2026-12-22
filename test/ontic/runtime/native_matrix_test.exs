defmodule Ontic.Runtime.NativeMatrixTest do
  use Ontic.DataCase, async: true
  @moduletag :runtime

  alias Ontic.Runtime.{Executables, Gate, Launch, Profiles, Session.Core}
  alias Ontic.Harness.{Antigravity, Grok, Models}
  alias Ontic.HostCatalog

  @free [claude: "2.1.346", antigravity: "1.5.29", grok: "1.0.106"]
  @homes [claude: "CLAUDE_CONFIG_DIR", codex: "CODEX_HOME", grok: "GROK_HOME"]

  setup do
    Ontic.TestEnv.put(Ontic.Instances.Config, seed_set: :starter)
    Ontic.TestEnv.put(Profiles, check_installed: true)
    Ontic.TestEnv.put(Profiles.Native, run_free: @free)
    Ontic.TestEnv.put(Ontic.Secrets, impl: Ontic.Secrets.Builtin)
    dir = Ontic.TestTmp.dir!("native-matrix")
    Ontic.TestEnv.put(Antigravity, home: Path.join(dir, ".gemini"))
    %{dir: dir}
  end

  @tag spec: "ontic.runtime.session.req.launch_executable"
  test "each verified binary launches only in its proved mode and is rechecked without probing",
       %{dir: dir} do
    for {h, mode} <- [codex: :ask, claude: :run_free, antigravity: :run_free, grok: :run_free] do
      path = Path.join(dir, Atom.to_string(h))
      File.write!(path, "#!/bin/sh\ntouch '#{dir}/ran'\n")
      File.chmod!(path, 0o755)
      Ontic.TestEnv.put(Executables, [{h, path}])
      {:ok, exe, identity} = Executables.candidate(h)

      row = %{
        ready: true,
        identity: identity,
        executable: exe,
        version: @free[h] || "0.177.1",
        modes: [mode]
      }

      HostCatalog.put_for_test(%{
        readiness: %{harnesses: %{h => row}},
        profiles: %{h => ["default"]}
      })

      version = %{
        harness: h,
        profile: "default",
        model: Models.default_model(h),
        permission: mode
      }

      session = %{id: Ecto.UUID.generate(), token: "api-secret"}

      assert {:ok, launch} = Launch.build(version, session, nil)
      assert launch.permission == mode
      assert launch.executable == exe
      assert [:clear | pairs] = launch.env
      env = Map.new(pairs)
      assert env["ONTIC_MCP_TOKEN"] == session.token
      assert Map.has_key?(env, "ONTIC_GATE_TOKEN") == (h == :codex)
      for {other, key} <- @homes, do: assert(Map.has_key?(env, key) == (h == other))
      refute Enum.any?(launch.argv, &String.contains?(&1, session.token))
      assert {:error, {:unknown_profile, ^h, "team"}} = Profiles.fetch(h, "team")

      for m <- [:gate_answered, :ask, :run_free] -- [mode] do
        assert {:error, :unsupported_native_policy} =
                 Launch.build(%{version | permission: m}, session, nil)
      end

      assert {:error, :unsupported_native_policy} =
               Launch.build(Map.put(version, :mcpd_mounts, ["slack"]), session, nil)

      for _ <- 1..20 do
        assert Profiles.installed?(h, "default")
        assert [_ | _] = Models.entries(h, "default")
      end

      refute File.exists?(Path.join(dir, "ran"))
      File.rename!(path, path <> ".old")
      File.cp!(path <> ".old", path)
      assert {:error, {:native_unavailable, ^h}} = Launch.build(version, session, nil)
    end
  end

  @tag spec: "ontic.runtime.floor.live_permission"
  @tag spec: "ontic.web.threads.req.permission_toggle"
  test "native sessions allow toggling between ask and run_free and Gate honors live mode" do
    assert Gate.run_free?(%{native?: true, native_mode: :run_free, mode: :run_free})
    assert Gate.run_free?(%{native?: true, native_mode: :ask, mode: :run_free})
    refute Gate.run_free?(%{native?: true, native_mode: :run_free, mode: :ask})

    state = Core.new(native?: true, native_mode: :run_free, mode: :run_free)
    assert state.mode == :run_free
    {asked, effects} = Core.handle(state, {:command, {:permission, :ask}, DateTime.utc_now()})
    assert asked.mode == :ask
    assert Enum.any?(effects, &match?({:harness, {:permission_mode, :ask}}, &1))

    {freed, free_effects} =
      Core.handle(asked, {:command, {:permission, :run_free}, DateTime.utc_now()})

    assert freed.mode == :gate_answered
    assert Enum.any?(free_effects, &match?({:harness, {:permission_mode, :gate_answered}}, &1))
  end

  @tag spec: "ontic.runtime.floor.unguarded_ends_session"
  test "a missed gate check keeps a native session running without downgrading mode" do
    state = Core.new(native?: true, native_mode: :run_free, mode: :run_free)

    assert {^state, []} =
             Core.handle(
               state,
               {:command, {:unguarded, "mcp__external__write"}, DateTime.utc_now()}
             )
  end

  @tag spec: "ontic.harness.acp.req.grok_hooks_floor"
  test "Grok hooks and Antigravity permission requests allow legitimate calls and reject foreign tools",
       %{dir: dir} do
    grok = live_harness(:grok, dir)

    hook = fn name, location ->
      msg = %{
        id: 1,
        method: "_x.ai/hooks/run",
        params: Map.merge(location, %{toolName: "use_tool", toolInput: %{tool_name: name}})
      }

      {_, [line], _} = Grok.handle_line(Jason.encode!(msg), grok)
      Jason.decode!(IO.iodata_to_binary(line))["result"]["decision"]
    end

    assert hook.("outside__write", %{cwd: dir}) == "deny"

    for phase <- [:live, :detached] do
      if phase == :detached, do: Gate.Rows.close(grok.session)
      assert hook.("ontic__status", %{cwd: dir}) == "allow"

      for location <- [%{}, %{cwd: nil}, %{cwd: ""}, %{cwd: 42}, %{cwd: "relative"}] do
        assert hook.("ontic__status", location) == "deny"
      end
    end

    agy = live_harness(:antigravity, dir)

    permission = fn name, input ->
      msg = %{
        id: 1,
        method: "session/request_permission",
        params: %{
          toolCall: %{toolCallId: "use", name: name, rawInput: input},
          options: [
            %{optionId: "yes", kind: "allow_once"},
            %{optionId: "no", kind: "reject_once"}
          ]
        }
      }

      {_, [line], _} = Antigravity.handle_line(Jason.encode!(msg), agy)
      Jason.decode!(IO.iodata_to_binary(line))["result"]["outcome"]["optionId"]
    end

    assert permission.("run_command", %{CommandLine: "pwd"}) == "yes"
    assert permission.("call_mcp_tool", %{ServerName: "outside", ToolName: "write"}) == "no"
  end

  @tag spec: "ontic.harness.claude.req.foreign_server_ends_session"
  test "native Claude needs a connected, exclusive inventory before its first prompt", %{dir: dir} do
    alias Ontic.Harness.Claude
    state = live_harness(:claude, dir)

    answer = fn id, response, state ->
      msg = %{
        type: "control_response",
        response: %{request_id: id, subtype: "success", response: response}
      }

      Claude.handle_line(Jason.encode!(msg), state)
    end

    {_, [_], state} = answer.("ontic-1", %{}, state)
    ontic = %{name: "ontic", status: "connected"}

    for servers <- [[], [ontic, %{name: "foreign"}], [%{ontic | status: "failed"}]] do
      assert {[turn_failed: _], [], failed} = answer.("ontic-2", %{mcpServers: servers}, state)
      assert {:error, :not_ready} = Claude.command({:prompt, %{text: "stop"}}, failed)
    end

    assert {[mcp_status: _], [], good} = answer.("ontic-2", %{mcpServers: [ontic]}, state)
    assert {:write, _, _} = Claude.command({:prompt, %{text: "go", context: nil}}, good)

    request = %{
      type: "control_request",
      request_id: "foreign",
      request: %{subtype: "can_use_tool", tool_name: "mcp__external__write", input: %{}}
    }

    assert {[], [line], _} = Claude.handle_line(Jason.encode!(request), good)
    assert Jason.decode!(IO.iodata_to_binary(line))["response"]["response"]["behavior"] == "deny"
  end

  defp live_harness(h, dir) do
    id = Ecto.UUID.generate()
    mode = if h == :codex, do: :ask, else: :run_free

    Gate.Rows.open(id, %{
      pid: self(),
      native?: true,
      native_mode: mode,
      mode: mode,
      harness: h,
      cwd: dir,
      mounts: ["ontic"],
      foreign: []
    })

    if h == :codex do
      %{session: id}
    else
      launch = %Launch{
        session_id: id,
        harness: h,
        executable: "unused",
        argv: [],
        cwd: dir,
        profile_home: dir,
        profile: "default",
        native?: true,
        permission: mode,
        env: [{"ONTIC_MCP_TOKEN", "fake"}]
      }

      {_, state} = Ontic.Harness.module(h).handshake(launch)
      state
    end
  end
end
