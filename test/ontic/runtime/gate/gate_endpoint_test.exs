defmodule Ontic.Runtime.Gate.GateEndpointTest do
  # POST /gate on the agent endpoint, for live sessions on the fake harness:
  # the hot path from memory, the bearer, a hold that answers at once in an
  # ask-me session, and Run free's walls.
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  alias Ontic.{Agents, FakeHarness, Holds, Pending, Repo, Runtime}
  alias Ontic.Holds.Hold
  alias Ontic.Runtime.Gate
  alias Ontic.Runtime.Gate.Rows
  alias OnticWeb.Agent.GateController
  alias Ontic.Sessions.Session

  @manifest Path.expand("../../../fixtures/mcpd-policy/tools.json", __DIR__)
  @other "/Users/example/dev/home/other"

  defp token(log, id) do
    assert eventually(fn -> Enum.any?(FakeHarness.starts(log), &(&1["session"] == id)) end)
    start = Enum.find(FakeHarness.starts(log), &(&1["session"] == id))
    start["env"]["ONTIC_MCP_TOKEN"]
  end

  defp post(path, body, bearer) do
    OnticWeb.ConnCase.build_conn()
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> then(
      &if bearer, do: Plug.Conn.put_req_header(&1, "authorization", "Bearer " <> bearer), else: &1
    )
    |> Phoenix.ConnTest.dispatch(OnticWeb.AgentEndpoint, :post, path, Jason.encode!(body))
  end

  defp gate(id, bearer, call), do: post("/gate", Map.put(call, "session", id), bearer)

  defp bash(command, tool_use_id, cwd \\ nil),
    do: %{"tool" => "Bash", "command" => command, "tool_use_id" => tool_use_id, "cwd" => cwd}

  defp worker!(s, ticket, opts \\ []) do
    worktree = Ontic.TestTmp.dir!("wt-" <> ticket)
    start!(s.worker, [kind: :worker, ticket_ref: ticket, worktree: worktree] ++ opts)
  end

  @tag spec: "ontic.runtime.floor.gate_hot_path"
  @tag spec: "ontic.runtime.floor.scenario.allow_and_deny_from_memory"
  @tag spec: "ontic.runtime.floor.typing_note"
  test "MCP allow and deny answer from memory without database or disk calls, and typing carries an allow note",
       %{seeded: s, log: log} do
    dir = Ontic.TestTmp.dir!("mcpd-policy")
    manifest = Path.join(dir, "tools.json")
    File.cp!(@manifest, manifest)
    put_env(Ontic.Mcpd.Policy, tools_path: manifest)

    id = start!(s.pm)
    bearer = token(log, id)

    assert %{domain: :work, mcpd_tools: %{"slack" => _}} = Rows.get(id)
    File.rm!(manifest)

    requests =
      Task.async(fn ->
        receive do
          :check ->
            for {tool, tool_use_id} <- [
                  {"slack_search_messages", "toolu_01"},
                  {"slack_post_message", "toolu_02"}
                ] do
              gate(id, bearer, %{
                "tool" => "mcp__slack__" <> tool,
                "tool_use_id" => tool_use_id,
                "cwd" => dir
              })
              |> Phoenix.ConnTest.json_response(200)
            end
        end
      end)

    parent = self()
    request_pid = requests.pid
    handler = "gate-hot-path-#{System.unique_integer()}"
    trace = :trace.session_create(:s2_gate_disk, parent, [])
    :trace.function(trace, {Ontic.Ops.Disk, :_, :_}, true, [])
    :trace.process(trace, request_pid, true, [:call])

    :telemetry.attach(
      handler,
      [:ontic, :repo, :query],
      fn _, _, _, _ -> if self() == request_pid, do: send(parent, :query) end,
      nil
    )

    try do
      send(request_pid, :check)

      assert [%{"decision" => "allow"}, %{"decision" => "deny", "reason" => reason}] =
               Task.await(requests)

      assert reason == Gate.outbox_text()

      delivered = :trace.delivered(trace, request_pid)
      assert_receive {:trace_delivered, ^request_pid, ^delivered}
      refute_received {:trace, ^request_pid, :call, {Ontic.Ops.Disk, _, _}}
      refute_received :query
    after
      :telemetry.detach(handler)
      :trace.session_destroy(trace)
    end

    assert Rows.checked?(id, "toolu_01")
    assert Rows.checked?(id, "toolu_02")

    note =
      "Allowed. Typing into another session skips Ontic's record and sender line. For an Ontic session, messages_send reaches it."

    assert {:allow, ^note} = Gate.check(Rows.get(id), bash("hc send x hi", nil))
    assert {:allow, nil} = Gate.check(Rows.get(id), bash("relay list", nil))

    assert %{"decision" => "allow", "reason" => ^note} =
             id
             |> gate(bearer, bash("hc send x hi", "typing-note"))
             |> Phoenix.ConnTest.json_response(200)

    assert count(Hold) == 0
  end

  @tag spec: "ontic.runtime.floor.desktop_pointer"
  test "Antigravity's hook reads the pointer to the desktop driver in agy's words, once",
       %{seeded: s, log: log} do
    Ontic.TestEnv.put(Ontic.Desktop, driver: "/opt/demo/cua-driver")
    id = start!(s.pm)
    bearer = token(log, id)
    call = %{"name" => "run_command", "args" => %{"CommandLine" => "screencapture a.png"}}
    ask = &post("/gate/desktop?session=#{id}", %{"cwd" => "/tmp", "toolCall" => call}, &1)

    assert ask.("another").status == 401
    why = Ontic.Desktop.pointer("/opt/demo/cua-driver")

    assert %{"decision" => "deny", "reason" => ^why} =
             bearer |> ask.() |> Phoenix.ConnTest.json_response(200)

    assert %{} == bearer |> ask.() |> Phoenix.ConnTest.json_response(200)
  end

  @tag spec: "ontic.runtime.floor.own_artifacts_follow_permission"
  @tag spec: "ontic.runtime.floor.scenario.exoterm_publish_allowed"
  @tag spec: "ontic.runtime.floor.run_free_no_floor"
  @tag spec: "ontic.runtime.floor.hello_or_ask_him"
  test "a run-free agent starts at once, publishes and deletes on Exoterm, denies Slack/Jira writes to outbox, and holds delete after Ask me",
       %{seeded: s, log: log} do
    {:ok, %{agent: pm, version: %{permission: :run_free}}} =
      Agents.create(:owner, %{
        slug: "gate-free-#{System.unique_integer([:positive])}",
        name: "Gate Free PM",
        kind: :chat,
        project_id: s.triage.id,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :run_free,
        mcpd_mounts: ["exoterm-artifacts", "slack", "jira"]
      })

    id = start!(pm)
    bearer = token(log, id)
    say!(id, "m-1", "Start.")
    assert eventually(fn -> length(FakeHarness.prompts(log)) == 1 end)
    assert Repo.get!(Session, id).mode == nil
    assert FakeHarness.entries(log, "permission_mode") == []
    await_status(id, :idle)

    mcp = &%{"tool" => &1, "tool_use_id" => &2, "input" => &3}
    outbox = "Use outbox.draft so your draft survives and lists its cited facts."

    publish =
      gate(
        id,
        bearer,
        mcp.("mcp__exoterm-artifacts__artifact_publish", "toolu_11", %{
          "title" => "Poller report",
          "type" => "html",
          "content" => "<h1>Poller</h1>"
        })
      )

    assert %{"decision" => "allow"} = Phoenix.ConnTest.json_response(publish, 200)

    delete = &mcp.("mcp__exoterm-artifacts__artifact_delete", &1, %{"id" => "a-7"})

    assert %{"decision" => "allow"} =
             gate(id, bearer, delete.("toolu_10")) |> Phoenix.ConnTest.json_response(200)

    for {tool, input, tool_use_id} <- [
          {"mcp__slack__slack_post_message", %{"channel" => "#support-triage"}, "toolu_13"},
          {"mcp__jira__jira_create_issue", %{"project" => "TRI"}, "toolu_14"}
        ] do
      assert %{"decision" => "deny", "reason" => ^outbox} =
               gate(id, bearer, mcp.(tool, tool_use_id, input))
               |> Phoenix.ConnTest.json_response(200)
    end

    assert count(Hold) == 0

    # Ask me reaches the gate row at once, and the ask-me floor holds the delete.
    assert {:ok, :ask} = Ontic.Runtime.Session.set_permission(id, :ask)
    assert eventually(fn -> Rows.get(id).mode == :ask end)

    assert %{"decision" => "hold"} =
             gate(id, bearer, delete.("toolu_12")) |> Phoenix.ConnTest.json_response(200)

    assert %Hold{kind: :tool, class: :remote_delete, status: :pending} = hold = Repo.one!(Hold)
    assert hold.tool == "mcp__exoterm-artifacts__artifact_delete"

    # The card, the relay and the approval name the artifact, and the retry's
    # digest needs that input.
    command = ~s(mcp__exoterm-artifacts__artifact_delete {"id":"a-7"})
    assert hold.payload["command"] == command
    assert hold.target == command
    assert Holds.message(hold, :approved, nil) =~ command
    assert [%{summary: summary}] = Pending.open_for(:hold, "hold_id", hold.id)
    assert summary =~ command
    assert count(Hold) == 1
  end

  test "a multi-megabyte tool call reaches the gate instead of a 413" do
    call = %{"tool" => "Write", "input" => %{"content" => String.duplicate("a", 7_900_000)}}
    assert post("/gate", call, nil).status == 401
  end

  @tag spec: "ontic.runtime.floor.gate_bearer"
  @tag spec: "ontic.runtime.floor.scenario.wrong_bearer_refused"
  test "a missing, foreign or revoked bearer gets 401 and records nothing", %{seeded: s, log: log} do
    s1 = start!(s.pm)
    s2 = worker!(s, "bw-1")
    s3 = worker!(s, "bw-2")
    b2 = token(log, s2)
    b3 = token(log, s3)

    :ok = Runtime.close(s3)
    await_status(s3, :ended)

    for bearer <- [nil, b2, b3, "ontic_not-a-bearer"] do
      assert gate(s1, bearer, bash("rm -rf #{@other}", "toolu_09")).status == 401
    end

    assert GateController.check(OnticWeb.ConnCase.build_conn(), %{"session" => s1}).status == 401
    assert gate(s3, b3, bash("rm -rf #{@other}", "toolu_10")).status == 401

    refute Rows.checked?(s1, "toolu_09")
    assert count(Hold) == 0
  end

  @tag spec: "ontic.runtime.floor.hold_denies_at_once"
  @tag spec: "ontic.runtime.floor.scenario.hold_answers_at_once"
  test "a hold writes its row and item in one change and denies at once with its ref",
       %{seeded: s, log: log} do
    id = worker!(s, "bw-9k1", permission: :ask)
    bearer = token(log, id)
    command = "rm -rf #{@other}"

    conn =
      OnticWeb.ConnCase.build_conn()
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> bearer)

    {micros, conn} =
      :timer.tc(fn ->
        GateController.check(conn, Map.put(bash(command, "toolu_03"), "session", id))
      end)

    assert micros < 4_000_000

    %Hold{} = hold = Repo.one!(Hold)
    assert %{"decision" => "hold", "reason" => reason} = Phoenix.ConnTest.json_response(conn, 200)

    assert reason ==
             "Held for Owner as hold #{hold.ref}. You will get their answer as a message. Do not retry before then."

    assert %Hold{kind: :tool, class: :delete, status: :pending, tool: "Bash"} = hold
    assert hold.payload["command"] == command
    assert hold.session_id == id
    assert hold.agent_id == s.worker.id

    [item] = Pending.open_for(:hold, "hold_id", hold.id)
    assert item.refs["hold"] == hold.ref

    changes =
      Repo.all(
        from r in "change_rows",
          where: r.row_id in ^[hold.id, item.id],
          distinct: true,
          select: r.change_id
      )

    assert length(changes) == 1
    assert Rows.checked?(id, "toolu_03")
  end
end
