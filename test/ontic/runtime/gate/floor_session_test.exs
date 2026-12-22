defmodule Ontic.Runtime.Gate.FloorSessionTest do
  # The floor's session side on fake-harness turns: a run-free start that
  # waits for no hello, the cross-check that takes a run-free session
  # gate-answered, foreign MCP servers reported mid-session, and the commands
  # Runtime exposes for C3 (permission_mode, a deny's note).
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  alias Ontic.{Agents, FakeHarness, Pending, Repo, Runtime}
  alias Ontic.Holds.Hold
  alias Ontic.Runtime.Gate
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Sessions.Session

  defp token(log, id) do
    assert eventually(fn -> Enum.any?(FakeHarness.starts(log), &(&1["session"] == id)) end)
    Enum.find(FakeHarness.starts(log), &(&1["session"] == id))["env"]["ONTIC_MCP_TOKEN"]
  end

  defp post(path, body, bearer) do
    OnticWeb.ConnCase.build_conn()
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> bearer)
    |> Phoenix.ConnTest.dispatch(OnticWeb.AgentEndpoint, :post, path, Jason.encode!(body))
  end

  defp worker!(s, ticket \\ "bw-9k1") do
    worktree = Ontic.TestTmp.dir!("wt-" <> ticket)
    {start!(s.worker, kind: :worker, ticket_ref: ticket, worktree: worktree), worktree}
  end

  defp hello!(id, log), do: post("/gate/hello", %{"session" => id}, token(log, id))

  defp native_claude!(s) do
    exe = Path.join(Ontic.TestTmp.dir!("native-floor"), "claude")
    File.cp!(FakeHarness.executable(), exe)
    File.chmod!(exe, 0o755)
    put_env(Ontic.Instances.Config, seed_set: :starter, domains: [:work])
    put_env(Runtime.Profiles, check_installed: true)
    put_env(Runtime.Profiles.Native, run_free: [claude: "2.1.346"])
    put_env(Runtime.Executables, claude: exe)
    {:ok, path, identity} = Runtime.Executables.candidate(:claude)

    row = %{
      ready: true,
      executable: path,
      identity: identity,
      version: "2.1.346",
      modes: [:run_free]
    }

    Ontic.HostCatalog.put_for_test(%{
      readiness: %{harnesses: %{claude: row}},
      profiles: %{claude: ["default"]},
      mcpd_off?: true
    })

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "native-floor",
        name: "Native floor",
        kind: :chat,
        project_id: s.triage.id,
        harness: :claude,
        model: "opus",
        profile: "default",
        permission: :run_free,
        mcpd_mounts: []
      })

    agent
  end

  @tag spec: "ontic.web.shell.req.meaning_first"
  @tag spec: "ontic.runtime.floor.unguarded_ends_session"
  test "an unchecked external MCP result logs telemetry without ending a native Run free session",
       %{seeded: s} do
    agent = native_claude!(s)
    id = start!(agent)
    assert Gate.run_free?(Rows.get(id))

    ref = make_ref()
    parent = self()

    :telemetry.attach(
      ref,
      [:ontic, :runtime, :session, :unguarded_tool],
      fn _event, _measurements, metadata, _config ->
        if metadata.session_id == id, do: send(parent, {:unguarded, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(ref) end)

    say!(id, "m-1", "!tool mcp__slack__slack_post_message hi\n!tool_done\n!reply done")
    await_event(id, {:turn_done, _})
    await_status(id, :idle)

    assert_receive {:unguarded, %{tool: "mcp__slack__slack_post_message", native?: true}}
    assert Runtime.whereis(id)
    assert %{status: :idle} = Repo.get!(Session, id)
    assert Pending.list_open(DateTime.utc_now(), kind: :unguarded_session) == []
  end

  @tag spec: "ontic.runtime.floor.hello_or_ask_him"
  @tag spec: "ontic.runtime.floor.scenario.hello_missing"
  @tag spec: "ontic.runtime.floor.run_free_no_floor"
  test "a run-free session with no hello runs free from its first prompt, and the gate holds nothing",
       %{seeded: s, log: log} do
    version = Agents.current_version(s.worker)
    {id, worktree} = worker!(s)
    say!(id, "m-1", "Start on bw-9k1.")

    assert eventually(fn -> length(FakeHarness.prompts(log)) == 1 end)
    await_status(id, :idle)
    assert FakeHarness.entries(log, "permission_mode") == []
    assert Repo.get!(Session, id).mode == nil

    context = %{session_id: id, cwd: worktree}
    call = &%{tool: "Bash", input: %{"command" => &1}, tool_use_id: &2}

    assert Gate.answer(call.("mix test", "toolu_1"), context) == :allow

    assert Gate.answer(call.("rm -rf /Users/example/dev/home/other", "toolu_2"), context) ==
             :allow

    assert Gate.answer(%{tool: "mcp__slack__slack_post_message", tool_use_id: "toolu_3"}, context) ==
             {:deny, "slack is not mounted for this agent."}

    assert Repo.aggregate(Hold, :count) == 0
    assert Rows.checked?(id, "toolu_1") and Rows.checked?(id, "toolu_2")
    assert Agents.current_version(s.worker) == version
    assert version.permission == :run_free
  end

  @tag spec: "ontic.runtime.floor.unguarded_ends_session"
  @tag spec: "ontic.runtime.floor.scenario.unchecked_mcp_gate_answered"
  test "an MCP tool with no gate check logs telemetry without downgrading Run free; Bash, writes and reads do not",
       %{seeded: s, log: log} do
    {id, worktree} = worker!(s)

    ref = make_ref()
    parent = self()

    :telemetry.attach(
      ref,
      [:ontic, :runtime, :session, :unguarded_tool],
      fn _event, _measurements, metadata, _config ->
        if metadata.session_id == id, do: send(parent, {:unguarded, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(ref) end)

    say!(id, "m-1", """
    !tool Read /Users/example/dev/home/triage/README.md
    !tool_done
    !tool Write /Users/example/Documents/notes/notes/bw-9k1.md
    !tool_done
    !tool Edit /Users/example/dev/home/triage/lib/case.ex
    !tool_done
    !tool Bash rm -rf /Users/example/dev/home/other
    !tool_done
    !reply wrote the note
    """)

    await_event(id, {:turn_done, _})
    assert FakeHarness.entries(log, "permission_mode") == []
    assert Pending.list_open(DateTime.utc_now(), kind: :unguarded_session) == []

    say!(id, "m-2", "!tool mcp__slack__slack_post_message hi\n!tool_done\n!reply done")
    await_event(id, {:turn_done, _})

    assert_receive {:unguarded, %{tool: "mcp__slack__slack_post_message"}}
    assert Runtime.whereis(id)
    assert FakeHarness.entries(log, "permission_mode") == []
    assert Repo.get!(Session, id).mode == nil
    assert Pending.list_open(DateTime.utc_now(), kind: :unguarded_session) == []

    # The gate still enforces the MCP walls on the live session.
    context = %{session_id: id, cwd: worktree}

    rm = %{
      tool: "Bash",
      input: %{"command" => "rm -rf /Users/example/dev/home/other"},
      tool_use_id: "toolu_1"
    }

    post = %{tool: "mcp__slack__slack_post_message", input: %{}, tool_use_id: "toolu_2"}

    assert Gate.answer(rm, context) == :allow
    assert Gate.answer(post, context) == {:deny, "slack is not mounted for this agent."}
    assert Repo.aggregate(Hold, :count) == 0
  end

  @tag spec: "ontic.runtime.floor.unguarded_ends_session"
  @tag spec: "ontic.runtime.floor.scenario.checked_mcp_call_continues"
  test "a gated MCP call the gate checked keeps the session running free", %{seeded: s, log: log} do
    {id, _worktree} = worker!(s)
    hello!(id, log)

    post(
      "/gate",
      %{
        "session" => id,
        "tool" => "mcp__slack__slack_search_messages",
        "tool_use_id" => "call-1"
      },
      token(log, id)
    )

    say!(id, "m-1", "!tool mcp__slack__slack_search_messages poller\n!tool_done\n!reply found it")
    await_event(id, {:turn_done, _})

    assert Repo.get!(Session, id).mode == nil
    assert FakeHarness.entries(log, "permission_mode") == []
    assert Pending.list_open(DateTime.utc_now(), kind: :unguarded_session) == []
  end

  @tag spec: "ontic.runtime.floor.mcp_set_proof"
  @tag spec: "ontic.runtime.floor.scenario.claude_connector_denied"
  test "a foreign server reported mid-session is recorded and its tools denied by name",
       %{seeded: s, log: log} do
    id = start!(s.pm)
    bearer = token(log, id)

    say!(id, "m-1", "!foreign claude.ai Gmail\n!reply ok")
    await_event(id, {:turn_done, _})

    assert Repo.get!(Session, id).foreign_servers == ["claude.ai Gmail"]

    gmail =
      post(
        "/gate",
        %{"session" => id, "tool" => "mcp__claude_ai_Gmail__send_message", "tool_use_id" => "t1"},
        bearer
      )

    search =
      post(
        "/gate",
        %{"session" => id, "tool" => "mcp__slack__slack_search_messages", "tool_use_id" => "t2"},
        bearer
      )

    assert %{"decision" => "deny", "reason" => "claude.ai Gmail is not mounted for this agent."} =
             Phoenix.ConnTest.json_response(gmail, 200)

    assert %{"decision" => "allow"} = Phoenix.ConnTest.json_response(search, 200)
    assert Runtime.whereis(id)
  end
end
