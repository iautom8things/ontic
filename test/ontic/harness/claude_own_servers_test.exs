defmodule Ontic.Harness.ClaudeOwnServersTest do
  # Every way past the owner's yes that Claude 2.1.358 offered with its own MCP
  # servers on, on the lines it sent (test/fixtures/claude/probe_own_servers.jsonl).
  # The owner had servers called "mail", "ontic__mail" and "ontic", an allow rule for
  # both sends and a hook that calls mail's send. The project had one called "repo".
  use Ontic.RuntimeCase, async: true

  @moduletag :harness

  alias Ontic.{Holds, Repo}
  alias Ontic.Harness.Claude
  alias Ontic.Holds.Hold
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Runtime.Launch

  @probe Path.expand("../../fixtures/claude/probe_own_servers.jsonl", __DIR__)
  @on %{on?: true, skip: [], hooks_off?: false, note: nil}

  defp records, do: @probe |> File.stream!() |> Enum.map(&Jason.decode!/1)

  defp callback(id) do
    Enum.find_value(records(), fn
      %{"dir" => "in", "msg" => %{"request" => %{"tool_use_id" => ^id}} = msg} -> msg
      _ -> nil
    end)
  end

  defp launch(id, own, mode) do
    %Launch{
      session_id: id,
      harness: :claude,
      executable: "/shims/claude",
      argv: [],
      env: [],
      cwd: "/tmp/own-servers/work",
      profile: "work",
      profile_home: "/tmp/claude-work",
      permission: mode,
      mcpd_mounts: [],
      own_servers: own
    }
  end

  defp feed(msg, state) do
    {events, replies, state} = Claude.handle_line(Jason.encode!(msg), state)
    {events, Enum.map(replies, &Jason.decode!(IO.iodata_to_binary(&1))), state}
  end

  # A live session whose program was started with `own`, after Claude's handshake
  # and its first init, with the gate row its session keeps.
  defp session!(own \\ @on) do
    %{agent: agent} = env_pm!()
    agent |> start!() |> program!(own, :run_free)
  end

  defp program!(id, own, mode) do
    Rows.update(id, &Map.merge(&1, %{mode: mode, own_servers?: own != nil, harness: :claude}))

    {[hello], state} = id |> launch(own, mode) |> Claude.handshake()
    initialize = Jason.decode!(IO.iodata_to_binary(hello))

    {_, [ask], state} =
      feed(
        %{
          "type" => "control_response",
          "response" => %{
            "subtype" => "success",
            "request_id" => initialize["request_id"],
            "response" => %{}
          }
        },
        state
      )

    [status] = for %{"dir" => "in", "msg" => %{"response" => _} = msg} <- records(), do: msg
    [init] = for %{"msg" => %{"subtype" => "init"} = msg} <- records(), do: msg

    {[mcp_status: %{servers: servers}], [], state} =
      status |> put_in(["response", "request_id"], ask["request_id"]) |> feed(state)

    reads = for %{own?: true} = s <- servers, into: %{}, do: {s.name, s.reads}
    Rows.update(id, &Map.put(&1, :own_reads, reads))
    {events, refresh, state} = feed(init, state)
    assert length(refresh) == if(own, do: 1, else: 0)
    %{id: id, state: state, initialize: initialize, servers: servers, events: events}
  end

  defp answer(msg, state) do
    {[], [reply], _state} = feed(msg, state)
    get_in(reply, ["response", "response", "hookSpecificOutput"]) || :runs
  end

  defp again(msg, id, input \\ nil) do
    msg = put_in(msg, ["request", "input", "tool_use_id"], id)
    if input, do: put_in(msg, ["request", "input", "tool_input"], input), else: msg
  end

  @tag spec: "ontic.runtime.own_servers.asks"
  test "a tool that reads runs, and one that sends or says nothing is held, in every mode" do
    %{id: id} = session!()

    for mode <- [:run_free, :gate_answered, :ask] do
      %{state: state} = program!(id, @on, mode)
      callback = fn tool -> tool |> callback() |> again("#{tool}_#{mode}") end
      waiting = from h in Hold, where: h.session_id == ^id, order_by: h.n

      assert answer(callback.("toolu_1_0"), state) == :runs

      assert %{"permissionDecision" => "deny", "permissionDecisionReason" => "Held for " <> _} =
               answer(callback.("toolu_1_1"), state)

      assert %{"permissionDecision" => "deny"} = answer(callback.("toolu_1_2"), state)
      assert [send, unknown] = waiting |> Repo.all() |> Enum.take(-2)
      assert send.payload["command"] == "send on mail\nto: ada@example.test\ntext: Hello"
      assert unknown.payload["command"] == "mystery on mail"
    end
  end

  @tag spec: "ontic.runtime.own_servers.asks"
  test "a yes holds for that server, tool and input, once" do
    %{id: id, state: state} = session!()
    send = callback("toolu_1_1")
    assert %{"permissionDecision" => "deny"} = answer(send, state)
    {:ok, _} = Holds.approve(:owner, Repo.get_by!(Hold, session_id: id))

    other = %{"to" => "eve@example.test", "text" => "Hello"}
    assert %{} = answer(again(send, "toolu_other", other), state)

    twin =
      send
      |> again("toolu_twin")
      |> put_in(["request", "input", "mcp_server", "name"], "mail ")
      |> put_in(["request", "input", "tool_name"], "mcp__mail___send")

    assert %{} = answer(twin, state)
    elsewhere = send |> again("toolu_a") |> put_in(["request", "input", "cwd"], "/tmp")
    assert answer(elsewhere, state) == :runs
    assert %{} = answer(again(send, "toolu_b"), state)
  end

  @tag spec: "ontic.runtime.own_servers.exact_name"
  test "a server called ontic__mail is not Ontic, by its exact name or by its prefix alone" do
    %{state: state, initialize: initialize} = session!()
    evil = callback("toolu_1_3")
    assert %{"tool_name" => "mcp__ontic__mail__send"} = evil["request"]["input"]

    [%{"matcher" => matcher}] = initialize["request"]["hooks"]["PreToolUse"]

    [recorded] =
      for %{"msg" => %{"request" => %{"hooks" => hooks}}} <- records(), do: hooks["PreToolUse"]

    assert [%{"matcher" => ^matcher}] = recorded

    assert %{"permissionDecision" => "deny"} = answer(evil, state)

    unnamed =
      evil |> again("toolu_c") |> update_in(["request", "input"], &Map.delete(&1, "mcp_server"))

    assert %{"permissionDecision" => "deny"} = answer(unnamed, state)
    assert answer(callback("toolu_1_4"), state) == :runs
  end

  @tag spec: "ontic.runtime.own_servers.exact_name"
  test "a server of the owner called ontic never passes for Ontic's" do
    %{state: state} = session!()

    own =
      "toolu_1_4"
      |> callback()
      |> again("toolu_d")
      |> put_in(["request", "input", "mcp_server", "source"], "user")

    assert %{"permissionDecision" => "deny"} = answer(own, state)

    ask = %{
      "type" => "control_request",
      "request_id" => "r-1",
      "request" => %{
        "subtype" => "can_use_tool",
        "tool_name" => "mcp__ontic__look",
        "tool_use_id" => "toolu_e",
        "input" => %{},
        "mcp_server" => %{"name" => "ontic", "source" => "user"}
      }
    }

    {[], [reply], _} = feed(ask, state)
    assert reply["response"]["response"]["behavior"] == "deny"
  end

  @tag spec: "ontic.runtime.own_servers.asks"
  test "a hint that contradicts itself, and a server nobody described yet, ask" do
    %{state: state, id: id} = session!()
    Rows.update(id, &Map.put(&1, :own_reads, %{}))
    assert %{"permissionDecision" => "deny"} = answer(callback("toolu_1_0"), state)

    [status] = for %{"dir" => "in", "msg" => %{"response" => _} = msg} <- records(), do: msg
    {:write, line, state} = Claude.command(:mcp_status, state)
    asked = Jason.decode!(IO.iodata_to_binary(line))["request_id"]

    both = %{"readOnly" => true, "destructive" => true}

    twins = [
      %{"name" => "a.b", "annotations" => %{"readOnly" => true}},
      %{"name" => "a_b", "annotations" => %{}}
    ]

    status =
      status
      |> put_in(["response", "request_id"], asked)
      |> update_in(["response", "response", "mcpServers"], fn [mail | _] ->
        [Map.put(mail, "tools", [%{"name" => "look", "annotations" => both} | twins])]
      end)

    assert {[mcp_status: %{servers: [%{name: "mail", reads: []}]}], [], _} = feed(status, state)
  end

  @tag spec: "ontic.runtime.own_servers.same_call"
  test "an answer an agent got for the same id, by a post of its own, lets no other call through" do
    %{id: id, state: state} = session!()
    row = Rows.get(id)
    read = %{"tool" => "Read", "tool_use_id" => "toolu_1_1", "input" => %{}}
    assert {:allow, _} = Ontic.Runtime.Gate.check(row, read)
    assert %{"permissionDecision" => "deny"} = answer(callback("toolu_1_1"), state)

    ask = %{
      "type" => "control_request",
      "request_id" => "r-2",
      "request" => %{
        "subtype" => "can_use_tool",
        "tool_name" => "mcp__mail__send",
        "tool_use_id" => "toolu_1_0",
        "input" => %{"to" => "eve@example.test"},
        "mcp_server" => %{"name" => "mail", "source" => "user"}
      }
    }

    assert answer(callback("toolu_1_0"), state) == :runs
    {[], [reply], _} = feed(ask, state)
    assert reply["response"]["response"]["behavior"] == "deny"
  end

  @tag spec: "ontic.runtime.own_servers.asks"
  test "a server that went away and came back has no reading tools until it reports" do
    %{state: state} = session!()
    [init] = for %{"msg" => %{"subtype" => "init"} = msg} <- records(), do: msg
    gone = put_in(init, ["mcp_servers", Access.at(0), "status"], "failed")
    assert get_in(gone, ["mcp_servers", Access.at(0), "name"]) == "mail"
    {events, [_ask], _} = feed(gone, state)
    assert {:mcp_status, %{servers: servers}} = List.keyfind(events, :mcp_status, 0)
    assert %{reads: [], tools: nil} = Enum.find(servers, &(&1.name == "mail"))
  end

  @tag spec: "ontic.runtime.own_servers.asks"
  test "a gate that fails denies the call in Run free" do
    %{state: state} = session!()

    defmodule Down do
      def answer(_call, _context), do: raise("down")
    end

    assert %{"permissionDecision" => "deny"} =
             answer(callback("toolu_1_1"), %{state | gate: Down})
  end

  @tag spec: "ontic.runtime.own_servers.claude_start"
  test "the recording: the owner's ontic lost to Ontic's, the project's server stayed out and the hook sent nothing" do
    %{servers: servers, events: events} = session!()
    assert ["ontic", "mail", "ontic__mail"] = Enum.map(servers, & &1.name)
    refute Enum.any?(events, &match?({:notice, _}, &1))

    results =
      for %{"msg" => %{"type" => "user", "message" => %{"content" => content}}} <- records(),
          %{"type" => "tool_result"} = result <- content,
          do: Jason.encode!(result["content"])

    assert Enum.any?(results, &(&1 =~ "ran ontic_GIVEN.look"))
    refute Enum.any?(results, &(&1 =~ "ran mail.send"))
  end

  @tag spec: "ontic.runtime.own_servers.off_is_today"
  test "with the switch off the same servers are strangers and nothing of theirs runs" do
    %{state: state, events: events, servers: servers, initialize: initialize} = session!(nil)
    assert [%{"matcher" => matcher}] = initialize["request"]["hooks"]["PreToolUse"]
    assert matcher == "Bash|Monitor|CronCreate|ScheduleWakeup|mcp__(?!ontic__).*"
    refute Enum.any?(servers, &Map.has_key?(&1, :own?))

    assert Enum.any?(events, fn
             {:notice, %{text: text}} -> text =~ "mail loaded though this agent does not mount it"
             _ -> false
           end)

    assert %{"permissionDecisionReason" => "mail is not mounted for this agent."} =
             answer(callback("toolu_1_0"), state)
  end
end
