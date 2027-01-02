defmodule Ontic.Runtime.NativeTest do
  use Ontic.DataCase, async: true
  @moduletag :runtime
  alias Ontic.Runtime.{HookPlan, Profiles, Executables, Launch, Gate.Rows}

  setup do
    Ontic.TestEnv.put(Ontic.Instances.Config, seed_set: :starter)
    Ontic.TestEnv.put(Profiles, check_installed: true)
    :ok
  end

  @tag spec: "ontic.runtime.session.req.launch_executable"
  test "no implicit account and no harness the catalog has not found ready" do
    Ontic.TestEnv.put(Profiles.Native, home: Path.join(Ontic.TestTmp.dir!("native"), ".codex"))
    assert {:error, {:unknown_profile, :codex, "team"}} = Profiles.fetch(:codex, "team")

    for harness <- [:codex, :claude, :grok, :antigravity] do
      assert [] = Profiles.list(harness)
      assert {:error, _} = Launch.executable(harness)
    end

    refute Ontic.Mcpd.Poller in Ontic.Application.children(true)

    assert {:error, "External tools are disabled."} =
             Ontic.Mcpd.Disabled.call_tool("jira", "jira_search", %{}, [])
  end

  @tag spec: "ontic.runtime.session.req.launch_executable"
  test "a relative or checkout-owned pin cannot fall through to an installed CLI" do
    dir = Ontic.TestTmp.dir!("pin")
    repo = Path.join(dir, "repo")
    File.mkdir_p!(Path.join(repo, ".git"))
    bin = Path.join(repo, "codex")
    File.write!(bin, "#!/bin/sh\nexit 0\n")
    File.chmod!(bin, 0o755)
    link = Path.join(dir, "bin")
    File.ln_s!(repo, link)

    for pin <- ["codex", bin, Path.join(link, "codex")] do
      Ontic.TestEnv.put(Executables, codex: pin)
      assert {:error, :unsafe_executable} = Executables.candidate()
    end
  end

  @tag spec: "ontic.runtime.floor.gate_bearer"
  test "a signed gate credential only works on its live session" do
    id = Ecto.UUID.generate()
    hash = Ontic.Sessions.McpToken.hash("example")
    Rows.open(id, %{pid: self(), token_hash: hash, native?: true})
    signed = HookPlan.token(id, hash)
    assert {:ok, _} = Rows.authorize(id, signed)
    assert :error = Rows.authorize(id, "example")
    assert :error = Rows.authorize(id, HookPlan.token("other", hash))
    assert :error = Rows.authorize(id, signed <> "bad")
    Rows.close(id)
    assert :error = Rows.authorize(id, signed)
  end

  @tag spec: "ontic.harness.codex.write_fence"
  test "permission proof rejects extra roots, network, or a missing hook" do
    cwd = System.tmp_dir!()

    policy = %{
      "cwd" => cwd,
      "approvalPolicy" => "on-request",
      "approvalsReviewer" => "user",
      "sandbox" => %{"type" => "workspaceWrite", "networkAccess" => false, "writableRoots" => []}
    }

    assert HookPlan.sandbox?(policy, cwd)
    scope = %{"runtimeWorkspaceRoots" => [cwd]}

    for roots <- [[cwd], [cwd, "/"], ["/"], nil, "bad", [123]] do
      fields = %{scope | "runtimeWorkspaceRoots" => roots}

      for extra <- [fields, %{"thread" => fields}, %{"thread" => %{"environments" => [fields]}}] do
        assert HookPlan.sandbox?(Map.merge(policy, extra), cwd) == (roots == [cwd])
      end
    end

    refute HookPlan.sandbox?(put_in(policy, ["sandbox", "networkAccess"], true), cwd)
    refute HookPlan.sandbox?(put_in(policy, ["sandbox", "writableRoots"], ["/"]), cwd)
    refute HookPlan.trusted?(%{"data" => []})

    # HookPlan strips only Ontic/mcpd secret env vars (never inherit="none") and supports :run_free.
    for perm <- [:ask, :run_free] do
      argv = HookPlan.argv(perm)
      assert Enum.any?(argv, &(&1 =~ ~s(shell_environment_policy.inherit="all")))
      refute Enum.any?(argv, &(&1 =~ ~s(inherit="none")))
      assert Enum.any?(argv, &(&1 =~ "ONTIC_MCP_TOKEN" and &1 =~ "ONTIC_GATE_TOKEN"))
    end

    # Both settings drop the user's own extra folders, and Ask the network access too.
    for perm <- [:ask, :run_free] do
      assert "sandbox_workspace_write.writable_roots=[]" in HookPlan.argv(perm)
    end

    assert "sandbox_workspace_write.network_access=false" in HookPlan.argv(:ask)
    refute "sandbox_workspace_write.network_access=false" in HookPlan.argv(:run_free)

    run_free_policy = %{
      "cwd" => cwd,
      "approvalPolicy" => "untrusted",
      "sandbox" => %{"type" => "dangerFullAccess"}
    }

    assert HookPlan.sandbox?(run_free_policy, cwd, :run_free)
    refute HookPlan.sandbox?(run_free_policy, cwd, :ask)
    extra_root = Map.put(run_free_policy, "runtimeWorkspaceRoots", [cwd, "/"])
    refute HookPlan.sandbox?(extra_root, cwd, :run_free)
  end

  @tag spec: "ontic.harness.codex.write_fence"
  test "hooks of the user's own settings are off, and one that stays on refuses the session" do
    own = %{
      "key" => "/x/hooks.json:stop:0:0",
      "source" => "user",
      "enabled" => true
    }

    [_, ours, "-c", state | _] =
      Enum.drop_while(HookPlan.argv(:ask), &(not String.starts_with?(&1, "approval_policy")))
      |> Enum.drop(1)

    assert ours =~ "ONTIC_GATE_BIN"
    [trust] = Regex.run(~r/^hooks.state=\{(.*)\}$/, state, capture: :all_but_first)
    [hash] = Regex.run(~r/sha256:[0-9a-f]+/, trust)

    gate = %{
      "eventName" => "preToolUse",
      "enabled" => true,
      "trustStatus" => "trusted",
      "source" => "sessionFlags",
      "currentHash" => hash,
      "command" => ~s(exec "$ONTIC_GATE_BIN")
    }

    listed = &%{"data" => [%{"errors" => [], "hooks" => &1}]}
    assert HookPlan.trusted?(listed.([gate]))
    assert HookPlan.trusted?(listed.([%{own | "enabled" => false}, gate]))
    refute HookPlan.trusted?(listed.([own, gate]))
    refute HookPlan.trusted?(listed.([%{gate | "enabled" => false}]))

    # The last hooks.state replaces the ones before it, so Ontic's trust is in it too.
    assert HookPlan.without_hooks({:ok, listed.([own])}) == [
             "-c",
             ~s(hooks.state={"/x/hooks.json:stop:0:0"={enabled=false},#{trust}})
           ]

    assert HookPlan.without_hooks({:ok, listed.([])}) == []
    assert HookPlan.without_hooks({:error, :timed_out}) == []
  end

  @tag spec: "ontic.harness.codex.write_fence"
  test "Ontic reads the hooks of a Codex home before the session starts" do
    exe = Path.join(Ontic.TestTmp.dir!("codex-hooks"), "codex")

    File.write!(exe, """
    #!/bin/sh
    [ "$1" = app-server ] || { echo '[{"name":"docs"}]'; exit; }
    read -r _; echo '{"id":1,"result":{}}'
    read -r _; read -r _
    echo '{"id":2,"result":{"data":[{"errors":[],"hooks":[{"key":"/x/hooks.json:stop:0:0","enabled":true}]}]}}'
    read -r _
    """)

    File.chmod!(exe, 0o755)
    assert {:ok, ["-c", mcp, "-c", hooks]} = HookPlan.isolate(exe, [], "/")
    assert mcp == "mcp_servers.docs.enabled=false"
    assert {:ok, ["-c", ^hooks]} = HookPlan.isolate(exe, [], "/", ["docs"])
    assert hooks =~ ~s(hooks.state={"/x/hooks.json:stop:0:0"={enabled=false},)
  end

  test "ontic-gate forwards built-in read tools and prints .reason from /gate on deny" do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, {_ip, port}} = :inet.sockname(listen)

    serve_once = fn reply_json ->
      Task.async(fn ->
        {:ok, sock} = :gen_tcp.accept(listen, 5_000)
        {:ok, req} = :gen_tcp.recv(sock, 0, 5_000)

        resp =
          "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{byte_size(reply_json)}\r\nConnection: close\r\n\r\n" <>
            reply_json

        :ok = :gen_tcp.send(sock, resp)
        :gen_tcp.close(sock)
        req
      end)
    end

    env = [
      {"ONTIC_SESSION", "sess-1"},
      {"ONTIC_GATE_URL", "http://127.0.0.1:#{port}/gate"},
      {"ONTIC_GATE_TOKEN", "tok-1"}
    ]

    run_gate = fn payload ->
      tmp = Ontic.TestTmp.dir!("ontic-gate")
      in_path = Path.join(tmp, "in.json")
      File.write!(in_path, Jason.encode!(payload))

      System.cmd(
        "/bin/sh",
        ["-c", ~s("#{HookPlan.path()}" < "#{in_path}")],
        env: env,
        stderr_to_stdout: true
      )
    end

    # 1. Built-in Read tool is forwarded and allowed cleanly.
    t1 = serve_once.(~s({"decision":"allow"}))

    {out1, code1} =
      run_gate.(%{
        hook_event_name: "PreToolUse",
        tool_name: "Read",
        tool_input: %{file_path: "/tmp/a.ex"},
        cwd: "/tmp",
        tool_use_id: "tu-1"
      })

    assert code1 == 0, out1
    req1 = Task.await(t1, 5_000)
    assert req1 =~ ~s("tool":"Read")

    # 2. Denied /gate reply prints exact .reason to stderr instead of generic fallback.
    t2 = serve_once.(~s({"decision":"deny","reason":"Wait for hold h-42 before deleting."}))

    {out2, code2} =
      run_gate.(%{
        hook_event_name: "PreToolUse",
        tool_name: "Bash",
        tool_input: %{command: "rm -rf /etc/foo"},
        cwd: "/tmp",
        tool_use_id: "tu-2"
      })

    assert code2 == 2
    assert String.trim(out2) == "Wait for hold h-42 before deleting."
    _req2 = Task.await(t2, 5_000)
    :gen_tcp.close(listen)
  end
end
