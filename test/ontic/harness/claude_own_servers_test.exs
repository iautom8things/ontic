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
    agent |> start!() |> program!(own, :ask)
  end

  defp program!(id, own, mode) do
    Rows.update(id, &Map.merge(&1, %{mode: mode, own_servers?: own != nil, harness: :claude}))

    {[hello], state} = id |> launch(own, mode) |> Claude.handshake()
    initialize = Jason.decode!(IO.iodata_to_binary(hello))

    {_, [ask, _context], state} =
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

    own_servers = for %{own?: true} = s <- servers, do: s
    reads = Map.new(own_servers, &{&1.name, &1.reads})
    sources = Map.new(own_servers, &{&1.name, &1.source})
    Rows.update(id, &Map.merge(&1, %{own_reads: reads, own_sources: sources}))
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

  defp from_source(msg, source),
    do: put_in(msg, ["request", "input", "mcp_server", "source"], source)

  defp holds(id), do: Repo.all(from h in Hold, where: h.session_id == ^id, order_by: h.n)

  @tag spec: "ontic.runtime.own_servers.asks"
  test "on Ask me a tool that reads runs, and one that sends or says nothing is held" do
    %{id: id, state: state} = session!()
    assert answer(callback("toolu_1_0"), state) == :runs

    assert %{"permissionDecision" => "deny", "permissionDecisionReason" => "Held for " <> _} =
             answer(callback("toolu_1_1"), state)

    assert %{"permissionDecision" => "deny"} = answer(callback("toolu_1_2"), state)
    assert [send, unknown] = holds(id)
    assert send.payload["command"] == "send on mail\nto: ada@example.test\ntext: Hello"
    assert unknown.payload["command"] == "mystery on mail"
    assert Holds.thread_server(send) == "mail"
  end

  @tag spec: "ontic.runtime.own_servers.run_free"
  @tag spec: "ontic.runtime.own_servers.local"
  test "in Run free a local server asks nothing, and a connector or an unplaced one still does" do
    %{id: id} = session!()

    for mode <- [:run_free, :gate_answered] do
      %{state: state} = program!(id, @on, mode)
      call = fn tool, n -> tool |> callback() |> again("#{tool}_#{mode}_#{n}") end

      for tool <- ~w(toolu_1_0 toolu_1_1 toolu_1_2),
          do: assert(answer(call.(tool, 0), state) == :runs)

      before = length(holds(id))

      # The call and the report must agree, so neither alone makes a server local.
      for {source, n} <-
            Enum.with_index(["claudeai", "plugin", "dynamic", "managed", "project", nil]) do
        strict = "toolu_1_1" |> call.(n) |> from_source(source)
        assert %{"permissionDecision" => "deny"} = answer(strict, state)
      end

      for {source, n} <- Enum.with_index(["claudeai", "plugin", "dynamic", nil], 10) do
        Rows.update(id, &put_in(&1.own_sources["mail"], source))
        strict = "toolu_1_1" |> call.(n) |> from_source(source)
        assert %{"permissionDecision" => "deny"} = answer(strict, state)
        assert answer(call.("toolu_1_0", n), state) == :runs
      end

      strict = id |> holds() |> Enum.drop(before)
      assert length(strict) == 10
      assert Enum.all?(strict, &(Holds.thread_server(&1) == nil))
    end
  end

  @tag spec: "ontic.runtime.own_servers.evidence"
  test "the thread keeps a call that ran without a question, with its input" do
    %{id: id} = session!()
    %{state: state} = program!(id, @on, :run_free)
    assert answer(callback("toolu_1_1"), state) == :runs
    input = %{"to" => "ada@example.test", "text" => "Hello"}

    use = %{
      "type" => "tool_use",
      "id" => "toolu_1_1",
      "name" => "mcp__mail__send",
      "input" => input
    }

    message = %{"id" => "msg_1", "role" => "assistant", "content" => [use]}
    {events, [], _} = feed(%{"type" => "assistant", "message" => message}, state)

    assert {:tool_started, %{call_id: "toolu_1_1", name: "mcp__mail__send", input: ^input}} =
             List.keyfind(events, :tool_started, 0)

    assert Rows.verdict(id, "toolu_1_1") == :allow
  end

  @tag spec: "ontic.runtime.own_servers.local"
  test "an own server called slack asks each time, wherever it is from" do
    %{id: id} = session!()
    %{state: state} = program!(id, @on, :run_free)
    Rows.update(id, &put_in(&1.own_sources["slack"], "user"))

    slack =
      "toolu_1_1"
      |> callback()
      |> again("toolu_slack")
      |> put_in(["request", "input", "mcp_server", "name"], "slack")
      |> put_in(["request", "input", "tool_name"], "mcp__slack__send")

    assert %{"permissionDecision" => "deny"} = answer(slack, state)
    assert [hold] = holds(id)
    assert Holds.thread_server(hold) == nil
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

    # The recording is older than PowerShell in the matcher.
    assert [%{"matcher" => older}] = recorded
    assert older == String.replace(matcher, "PowerShell|", "")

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
    %{id: id} = session!()
    %{state: state} = program!(id, @on, :run_free)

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
    assert matcher == "Bash|Monitor|PowerShell|CronCreate|ScheduleWakeup|mcp__(?!ontic__).*"
    refute Enum.any?(servers, &Map.has_key?(&1, :own?))

    assert Enum.any?(events, fn
             {:notice, %{text: text}} -> text =~ "mail loaded though this agent does not mount it"
             _ -> false
           end)

    assert %{"permissionDecisionReason" => "mail is not mounted for this agent."} =
             answer(callback("toolu_1_0"), state)
  end
end
