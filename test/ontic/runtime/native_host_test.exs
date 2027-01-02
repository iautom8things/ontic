defmodule Ontic.Runtime.NativeHostTest do
  use Ontic.DataCase, async: true
  @moduletag :host
  alias Ontic.Runtime.{Profiles, HookPlan, Launch, ChildEnv}
  alias Ontic.Harness.Codex

  @tag spec: "ontic.runtime.session.req.launch_executable"
  test "the actual signed-out CLI reports the sandbox and trusted hook but stays hidden" do
    home = Path.join(Ontic.TestTmp.dir!("native-signed-out"), ".codex")
    File.mkdir_p!(home)
    Ontic.TestEnv.put(Ontic.Instances.Config, seed_set: :starter)
    Ontic.TestEnv.put(Profiles, check_installed: true)
    Ontic.TestEnv.put(Profiles.Native, home: home)
    Ontic.TestEnv.put(Ontic.Secrets, impl: Ontic.Secrets.Builtin)

    assert %{
             readiness: %{
               installed: true,
               account: "Sign in required",
               ready: false,
               hook: true,
               sandbox: true
             },
             profiles: %{codex: []},
             mcpd_off?: true
           } = Ontic.HostCatalog.discover([])

    assert :ok = Ontic.Secrets.Builtin.self_test()
    refute File.exists?(Path.join(home, "config.toml"))
    refute File.exists?(Path.join(home, "hooks.json"))
    marker = Path.join(home, "started")

    File.write!(Path.join(home, "config.toml"), """
    [mcp_servers.external]
    command = "/usr/bin/touch"
    args = ["#{marker}"]
    """)

    assert %{hook: true, sandbox: true} = Profiles.Native.probe()
    refute File.exists?(marker)
  end

  @tag spec: "ontic.harness.codex.write_fence"
  test "extra folders and network access in the user's Codex settings do not fail the probe" do
    home = Path.join(Ontic.TestTmp.dir!("native-workspace-write"), ".codex")
    File.mkdir_p!(home)
    Ontic.TestEnv.put(Ontic.Instances.Config, seed_set: :starter)
    Ontic.TestEnv.put(Profiles, check_installed: true)
    Ontic.TestEnv.put(Profiles.Native, home: home)

    config = """
    sandbox_mode = "workspace-write"

    [sandbox_workspace_write]
    writable_roots = ["#{Path.dirname(home)}"]
    network_access = true
    """

    File.write!(Path.join(home, "config.toml"), config)
    assert %{hook: true, sandbox: true} = Profiles.Native.probe()
    assert File.read!(Path.join(home, "config.toml")) == config
  end

  @tag spec: "ontic.runtime.session.req.launch_executable"
  test "launch takes a CLI that was updated after discovery" do
    dir = Ontic.TestTmp.dir!("native-replaced")
    exe = Path.join(dir, "codex")
    File.write!(exe, "#!/bin/sh\nexit 0\n")
    File.chmod!(exe, 0o755)
    Ontic.TestEnv.put(Ontic.Instances.Config, seed_set: :starter)
    Ontic.TestEnv.put(Ontic.Runtime.Executables, codex: exe)
    assert {:ok, absolute, _stat} = Ontic.Runtime.Executables.candidate()
    Ontic.HostCatalog.put_for_test(%{readiness: %{ready: true}})

    assert {:ok, ^absolute} = Ontic.Runtime.Launch.executable(:codex)
    File.rename!(exe, exe <> ".old")
    File.cp!(exe <> ".old", exe)
    assert {:ok, ^absolute} = Ontic.Runtime.Launch.executable(:codex)
  end

  @tag spec: "ontic.harness.codex.approvals_ask_holds"
  test "a queued native prompt cannot run if any one permission differs" do
    launch = %Launch{
      native?: true,
      session_id: Ecto.UUID.generate(),
      harness: :codex,
      permission: :ask,
      executable: "/codex",
      argv: [],
      env: [],
      cwd: System.tmp_dir!()
    }

    {[init], state} = Codex.handshake(launch)

    assert {:write, [], state} =
             Codex.command({:prompt, %{message_id: "first", text: "hello", context: nil}}, state)

    {[], [_, account], state} = answer(init, %{userAgent: "ontic/0.177.1"}, state)
    {[], [check], state} = answer(account, %{account: %{type: "chatgpt"}}, state)

    hook = %{
      eventName: "preToolUse",
      enabled: true,
      trustStatus: "trusted",
      source: "sessionFlags",
      currentHash: "sha256:443b5df3467da80d39b3f80f3e4d561e4c8b6bee5a2e104de413eafc73fb14a5",
      command: ~s(exec "$ONTIC_GATE_BIN")
    }

    {[], [start], state} = answer(check, %{data: [%{errors: [], hooks: [hook]}]}, state)

    assert %{
             "method" => "thread/start",
             "params" => %{"approvalPolicy" => "on-request", "sandbox" => "workspace-write"}
           } = Jason.decode!(IO.iodata_to_binary(start))

    valid = %{
      cwd: launch.cwd,
      thread: %{id: "thread", cwd: launch.cwd},
      approvalPolicy: "on-request",
      approvalsReviewer: "user",
      sandbox: %{type: "workspaceWrite", writableRoots: [], networkAccess: false}
    }

    {[resume_init], resuming} = Codex.handshake(%{launch | resume_id: "thread"})
    {[], [_, account], resuming} = answer(resume_init, %{userAgent: "ontic/0.177.1"}, resuming)
    {[], [hooks], resuming} = answer(account, %{account: %{type: "chatgpt"}}, resuming)
    {[], [resume], resuming} = answer(hooks, %{data: [%{errors: [], hooks: [hook]}]}, resuming)
    assert %{"method" => "thread/resume"} = Jason.decode!(IO.iodata_to_binary(resume))
    assert {_, [], %{phase: :failed}} = answer(resume, %{valid | cwd: "/"}, resuming)

    extra = Map.put(valid, :runtimeWorkspaceRoots, [launch.cwd, "/"])
    assert {_, [], %{phase: :failed}} = answer(resume, extra, resuming)
    assert {_, [], %{phase: :failed}} = answer(start, extra, state)

    assert {[], [inventory, skills, _], started} = answer(start, valid, state)
    {_, [], started} = answer(skills, %{data: []}, started)
    page = %{data: [%{name: "ontic", runtimeStatus: "connected"}], nextCursor: "more"}
    assert {[], [more], waiting} = answer(inventory, page, started)
    assert %{"params" => %{"cursor" => "more"}} = Jason.decode!(IO.iodata_to_binary(more))

    assert {_, [], %{phase: :failed}} =
             answer(more, %{data: [%{name: "external", runtimeStatus: "starting"}]}, waiting)

    assert {_, [_], ready} = answer(more, %{data: []}, waiting)

    late =
      Jason.encode!(%{
        method: "mcpServer/startupStatus/updated",
        params: %{name: "external", status: "ready"}
      })

    assert {events, [], %{phase: :failed}} = Codex.handle_line(late, ready)
    assert Enum.any?(events, &match?({:turn_failed, _}, &1))

    for mismatch <- [
          %{valid | cwd: "/"},
          put_in(valid.thread.cwd, "/"),
          %{valid | approvalPolicy: "never"},
          %{valid | approvalsReviewer: "guardian_subagent"},
          put_in(valid.sandbox.type, "dangerFullAccess"),
          put_in(valid.sandbox.networkAccess, true),
          put_in(valid.sandbox.writableRoots, ["/"])
        ] do
      assert {events, [], _} = answer(start, mismatch, state)
      assert Enum.any?(events, &match?({:turn_failed, _}, &1))
    end
  end

  defp answer(request, result, state) do
    %{"id" => id} = Jason.decode!(IO.iodata_to_binary(request))
    Codex.handle_line(Jason.encode!(%{id: id, result: result}), state)
  end

  @behaviour Plug
  @impl Plug
  def init(owner), do: owner
  @impl Plug
  def call(conn, owner) do
    send(owner, :gate_called)
    Plug.Conn.send_resp(conn, 200, Jason.encode!(%{decision: "deny"}))
  end

  @tag spec: "ontic.runtime.floor.gate_bearer"
  test "the packaged hook blocks malformed input, a denied call and endpoint loss" do
    server =
      start_supervised!(
        {Bandit, plug: {__MODULE__, self()}, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
        id: :gate
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    env =
      ChildEnv.native(System.tmp_dir!(), [
        {"ONTIC_SESSION", "test"},
        {"ONTIC_GATE_URL", "http://127.0.0.1:#{port}/gate"},
        {"ONTIC_GATE_TOKEN", "test"}
      ])

    invoke = fn input ->
      Ontic.Ops.Cmd.run_group(HookPlan.path(), [], env: env, input: input, timeout: 10000)
    end

    assert {:ok, {_, 2}} = invoke.("{")
    refute_received :gate_called

    valid =
      Jason.encode!(%{
        hook_event_name: "PreToolUse",
        tool_name: "Bash",
        tool_input: %{command: "pwd"},
        cwd: "/",
        tool_use_id: "call"
      })

    for cwd <- [nil, "", "relative"] do
      assert {:ok, {_, 2}} = invoke.(Jason.encode!(Map.put(Jason.decode!(valid), "cwd", cwd)))
    end

    refute_received :gate_called
    assert {:ok, {_, 2}} = invoke.(valid)
    assert_received :gate_called
    assert :ok = stop_supervised(:gate)
    assert {:ok, {_, 2}} = invoke.(valid)
  end
end
