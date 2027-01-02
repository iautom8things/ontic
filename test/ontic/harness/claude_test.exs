defmodule Ontic.Harness.ClaudeTest do
  # Ontic.Harness.Claude on the recordings in test/fixtures/claude: the
  # module's functions line by line, and whole sessions through
  # Runtime.start_session/2 against test/support/bin/claude, a fake that
  # replays a recording and logs its argv and stdin. No model call.
  use Ontic.RuntimeCase, async: true

  @moduletag :harness

  alias Ontic.{Agents, Canary, FakeHarness, Repo, Runtime}
  alias Ontic.Harness.Claude
  alias Ontic.Harness.History.Claude, as: History
  alias Ontic.Runtime.Launch
  alias Ontic.Sessions.{Session, Turn}

  @fixtures Path.expand("../../fixtures/claude", __DIR__)
  @bin Path.expand("../../support/bin", __DIR__)
  @claude_id "7b9fd138-364e-4dbd-9eba-979e65ee8680"
  @tool_msg "msg_011Chi7QNrhf6W5ZvFZApNCz"
  @text_msg "msg_011Chi7QXSdtHAJ2VgtJQ83z"

  defmodule StubGate do
    @moduledoc false
    # Stands in for stage C3's gate: reports each call to the test and denies.
    def answer(call, context) do
      send(Ontic.Env.fetch!(:claude_test_pid), {:gate, call, context})
      {:deny, "#{call.server} is not mounted for this agent."}
    end
  end

  ## Fixtures and the fake

  defp house_lines(version) do
    Ontic.Agents.HouseLines.text(Ontic.Tools.held(version),
      code_mode?: true,
      harness: :claude,
      runs_workers?: false
    )
  end

  defp records(name) do
    @fixtures
    |> Path.join(name)
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  # The lines Claude printed in a recording, as Claude printed them.
  defp claude_lines(name),
    do: for(%{"dir" => "in", "msg" => msg} <- records(name), do: Jason.encode!(msg))

  # The initialize exchange every session starts with.
  defp init_exchange do
    "turn_text_tool.jsonl"
    |> records()
    |> Enum.filter(&(&1["dir"] in ["out", "in"]))
    |> Enum.take(2)
  end

  defp script!(records) do
    path = Path.join(Ontic.TestTmp.dir!("claude-script"), "script.jsonl")
    File.write!(path, Enum.map_join(records, "", &(Jason.encode!(&1) <> "\n")))
    path
  end

  defp in_record(msg), do: %{"dir" => "in", "msg" => msg}
  defp out_record(msg \\ %{}), do: %{"dir" => "out", "msg" => msg}

  defp launch(attrs) do
    struct!(
      %Launch{
        session_id: "0193f1c2-7a4e-7b10-9c3d-5e6f7a8b9c0d",
        harness: :claude,
        executable: "/shims/claude",
        argv: [],
        env: [],
        cwd: "/tmp/ontic-work",
        profile: "work",
        profile_home: "/tmp/claude-work",
        permission: :ask,
        mcpd_mounts: []
      },
      attrs
    )
  end

  defp state(attrs \\ %{}), do: attrs |> launch() |> Claude.handshake() |> elem(1)

  # Feeds lines through handle_line/2: {events, replies, state}.
  defp feed(lines, state) do
    Enum.reduce(lines, {[], [], state}, fn line, {events, replies, state} ->
      {e, r, state} = Claude.handle_line(line, state)
      {events ++ e, replies ++ Enum.map(r, &Jason.decode!(IO.iodata_to_binary(&1))), state}
    end)
  end

  # Points the runtime at the fake claude replaying the script for the test's
  # sessions; returns the fake's log path.
  defp fake_claude!(script, extra_env \\ []) do
    log = Path.join(Ontic.TestTmp.dir!("fake-claude"), "claude.log")

    fake =
      FakeHarness.setup(
        profile_env: [{"FAKE_CLAUDE_SCRIPT", script}, {"FAKE_CLAUDE_LOG", log}] ++ extra_env
      )

    claude = Path.join(fake.shims, "claude")
    File.rm!(claude)
    File.ln_s!(Path.join(@bin, "claude"), claude)
    put_env(Ontic.Harness, modules: %{})
    log
  end

  # The recordings ran an asking PM. Create a fresh asking agent in the same
  # project so async tests never contend on the pre-committed triage-pm row.
  defp asking(agent) do
    v = Agents.current_version(agent)

    {:ok, %{agent: created}} =
      Agents.create(:owner, %{
        slug: "claude-ask-#{System.unique_integer([:positive])}",
        name: agent.name,
        kind: agent.kind,
        project_id: agent.project_id,
        harness: v.harness,
        model: v.model,
        profile: v.profile,
        permission: :ask
      })

    created
  end

  defp fake_log(log) do
    case File.read(log) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
      {:error, _} -> []
    end
  end

  defp stdin(log), do: for(%{"stdin" => msg} <- fake_log(log), do: msg)
  defp starts(log), do: for(%{"argv" => _} = start <- fake_log(log), do: start)

  defp agent!(attrs) do
    triage = Ontic.Projects.get_by_slug("triage", as: :owner)

    {:ok, %{agent: agent}} =
      Agents.create(
        :owner,
        Map.merge(
          %{
            slug: "claude-#{System.unique_integer([:positive])}",
            name: "Claude test agent",
            kind: :chat,
            project_id: triage.id,
            harness: :claude,
            model: "haiku",
            profile: "work",
            permission: :ask,
            instructions: "Answer briefly."
          },
          attrs
        )
      )

    agent
  end

  defp usage_bin!(out, exit_status \\ 0) do
    file = Path.join(Ontic.TestTmp.dir!("agent-usage"), "out.txt")
    File.write!(file, out)

    put_env(Ontic.Usage,
      env: [
        {"PATH", @bin <> ":" <> System.get_env("PATH", "")},
        {"FAKE_AGENT_USAGE_OUT", file},
        {"FAKE_AGENT_USAGE_EXIT", to_string(exit_status)}
      ]
    )
  end

  defp usage_rows(rows), do: Jason.encode!(rows)

  defp fake_bearer(suffix), do: Enum.join(["ontic", "test", "tok", suffix], "_")

  defp quota_rows do
    usage_rows([
      %{
        "profile" => "work",
        "tool" => "claude",
        "window" => "5h",
        "used_percent" => 100.0,
        "state" => "blocked",
        "ends_at" => "2026-12-04T15:00:00Z"
      },
      %{
        "profile" => "work",
        "tool" => "claude",
        "window" => "7d",
        "used_percent" => 46.0,
        "state" => "ok",
        "ends_at" => "2026-12-09T12:59:59Z"
      },
      %{
        "profile" => "k3",
        "tool" => "claude",
        "window" => "-",
        "used_percent" => nil,
        "state" => "error",
        "ends_at" => nil
      }
    ])
  end

  ## argv and the MCP config

  describe "argv" do
    setup do
      fake = FakeHarness.setup()
      put_env(Ontic.Harness, modules: %{})
      fake
    end

    @tag spec: "ontic.harness.claude.req.argv"
    @tag spec: "ontic.harness.claude.scn.argv_new_ask"
    @tag spec: "ontic.harness.claude.scn.argv_resume_run_free"
    @tag spec: "ontic.harness.claude.req.effort_hidden_always_load"
    test "argv builds ask-mode new and run-free resume flags and disallows volatile schedulers",
         %{shims: shims, root: root} do
      version = %{
        harness: :claude,
        model: "sonnet",
        profile: "work",
        permission: :ask,
        instructions: "Triage PM v4.",
        mcpd_mounts: []
      }

      session = %{
        id: "0193f1c2-7a4e-7b10-9c3d-5e6f7a8b9c0d",
        kind: :chat,
        token: fake_bearer("A1")
      }

      {:ok, launch} = Launch.build(version, session, nil)
      argv = Claude.argv(launch)

      assert launch.executable == Path.join(shims, "claude")
      assert Path.type(launch.executable) == :absolute
      refute Path.basename(launch.executable) == "cl"

      for flags <- [
            ["-p"],
            ["--input-format", "stream-json"],
            ["--output-format", "stream-json"],
            ["--verbose"],
            ["--include-partial-messages"],
            ["--replay-user-messages"],
            ["--model", "sonnet"],
            ["--strict-mcp-config"],
            ["--mcp-config", launch.mcp_config.path],
            [
              "--append-system-prompt",
              "Triage PM v4.\n\n" <>
                Ontic.Agents.WritingRule.text() <>
                "\n\n" <> house_lines(version)
            ],
            ["--session-id", "0193f1c2-7a4e-7b10-9c3d-5e6f7a8b9c0d"],
            ["--permission-mode", "default"],
            ["--permission-prompts", "host"],
            ["--permission-prompt-tool", "stdio"]
          ] do
        assert flags in Enum.chunk_every(argv, length(flags), 1), "argv lacks #{inspect(flags)}"
      end

      refute "--resume" in argv
      refute "bypassPermissions" in argv
      assert {"CLAUDE_CONFIG_DIR", Path.join([root, "homes", "claude-work"])} in launch.env

      # Run-free resume passes --resume, bypassPermissions, and the stdio prompt tool, and no tool is off.
      resume_version = %{
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :run_free,
        instructions: "",
        mcpd_mounts: []
      }

      resume_session = %{
        id: Ecto.UUID.generate(),
        kind: :chat,
        token: "t",
        resume_id: "7c1d0e2a-0b4f-4e8a-9d61-2f3b4c5d6e7f"
      }

      {:ok, resume_launch} = Launch.build(resume_version, resume_session, nil)
      resume_argv = Claude.argv(resume_launch)
      pairs = Enum.chunk_every(resume_argv, 2, 1)

      assert ["--resume", "7c1d0e2a-0b4f-4e8a-9d61-2f3b4c5d6e7f"] in pairs
      assert "--allow-dangerously-skip-permissions" in resume_argv
      assert ["--permission-mode", "bypassPermissions"] in pairs
      assert ["--permission-prompt-tool", "stdio"] in pairs
      refute "--disallowedTools" in argv or "--disallowedTools" in resume_argv
      refute "--session-id" in resume_argv
      refute "--permission-prompts" in resume_argv

      house =
        Ontic.Agents.WritingRule.text() <>
          "\n\n" <> house_lines(resume_version)

      assert ["--append-system-prompt", house] in pairs
    end

    @tag spec: "ontic.harness.claude.req.mcp_config_file"
    @tag spec: "ontic.harness.claude.scn.config_file_reference"
    test "the MCP config names exactly ontic and the mounts and references the bearer" do
      version = %{
        harness: :claude,
        model: "sonnet",
        profile: "work",
        permission: :ask,
        instructions: "",
        mcpd_mounts: ["mcpd"]
      }

      session = %{id: Ecto.UUID.generate(), kind: :chat, token: fake_bearer("A1")}

      {:ok, launch} = Launch.build(version, session, nil)
      %{"mcpServers" => servers} = Jason.decode!(launch.mcp_config.contents)

      assert Map.keys(servers) |> Enum.sort() == ["mcpd", "ontic"]
      assert servers["ontic"]["url"] == Launch.agent_url() <> "/mcp"

      assert servers["ontic"]["headers"]["Authorization"] ==
               "Bearer " <> "$" <> "{ONTIC_MCP_TOKEN}"

      assert servers["mcpd"]["url"] =~ ~r{/mcp/mcpd\z}
      refute launch.mcp_config.contents =~ fake_bearer("A1")
      refute Enum.any?([launch.executable | Claude.argv(launch)], &(&1 =~ fake_bearer("A1")))
      assert launch.mcp_config.path == Launch.mcp_config_path(session.id)
      refute String.starts_with?(launch.mcp_config.path, launch.cwd)
    end
  end

  @tag spec: "ontic.harness.claude.req.mcp_config_file"
  @tag spec: "ontic.harness.claude.scn.config_file_deleted"
  test "a config file that holds the bearer is gone after the session ends idle", %{seeded: s} do
    log = fake_claude!(script!(init_exchange()))

    put_env(
      Launch,
      Keyword.put(Ontic.Env.get(Launch), :claude_mcp_env_expansion, false)
    )

    id = start!(asking(s.pm), limits: %{idle_ms: 3_600_000, idle_recheck_ms: 3_600_000})
    {pid, ref} = monitor!(id)
    path = Launch.mcp_config_path(id)

    %{"mcpServers" => %{"ontic" => %{"headers" => %{"Authorization" => "Bearer " <> bearer}}}} =
      path |> File.read!() |> Jason.decode!()

    assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600

    assert eventually(fn -> starts(log) != [] end)
    state = :sys.get_state(pid)
    send(pid, {:timer, :idle, state.core.timers[:idle]})
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 20_000

    assert Repo.get!(Session, id).end_reason == :idle
    refute File.exists?(path)
    refute bearer =~ "{ONTIC_MCP_TOKEN}"
    assert [%{"argv" => argv}] = starts(log)
    refute Enum.any?(argv, &(&1 =~ bearer))
  end

  ## Lines to events

  @tag spec: "ontic.harness.claude.req.stream_events"
  @tag spec: "ontic.harness.claude.scn.text_tool_turn"
  test "a recorded turn gives its events in stream order with Claude's message ids" do
    {events, [], _state} = feed(claude_lines("turn_text_tool.jsonl"), state())

    kinds = Enum.map(events, &elem(&1, 0))
    assert hd(kinds) == :session_started
    assert Enum.take(kinds, -2) == [:usage, :turn_done]

    assert {:session_started,
            %{
              harness_session_id: @claude_id,
              model: "claude-haiku-5-5",
              version: "2.1.337",
              mcp: %{servers: ["ontic"], foreign: []}
            }} = hd(events)

    assert {:tool_started, %{name: "Bash", kind: :shell, summary: "echo C2-ALPHA"}} =
             Enum.find(events, &match?({:tool_started, _}, &1))

    assert {:tool_updated, %{status: :completed, summary: "C2-ALPHA"}} =
             Enum.find(events, &match?({:tool_updated, _}, &1))

    assert [{:text_delta, %{message_id: @text_msg, text: "C2-ALPHA"}}] =
             for({:text_delta, _} = e <- events, do: e)

    assert for({:message_done, %{message_id: id}} <- events, do: id) == [@tool_msg, @text_msg]
    index = &Enum.find_index(events, fn e -> e == &1 end)

    assert index.({:message_done, %{message_id: @text_msg, role: :assistant}}) >
             index.({:text_delta, %{message_id: @text_msg, text: "C2-ALPHA"}})

    assert {:usage,
            %{
              input: 4,
              output: 99,
              cache_read: 28_601,
              cache_write: 28_727,
              cache_write_5m: 0,
              cache_write_1h: 28_727,
              cost_usd: cost
            }} = Enum.find(events, &match?({:usage, _}, &1))

    assert_in_delta cost, 0.00608131, 1.0e-9
    assert List.last(events) == {:turn_done, %{stop: :end_turn}}
  end

  @tag spec: "ontic.harness.claude.req.stream_events"
  @tag spec: "ontic.usage.parts"
  test "a turn counts its subagents' tokens, whose price Claude counts too" do
    result = fn line -> match?(%{"type" => "result"}, line) end

    first =
      "test/fixtures/claude/probe_cl2_stop_and_wake.jsonl"
      |> File.stream!()
      |> Stream.map(&Jason.decode!/1)
      |> Stream.map(&(&1["msg"] || &1))
      |> Enum.find(result)

    {events, _lines, _state} = Claude.handle_line(Jason.encode!(first), state())
    {:usage, usage} = Enum.find(events, &match?({:usage, _}, &1))

    # The main conversation alone wrote 16,019 tokens to the cache, all for an hour.
    assert %{input: 6, output: 538, cache_read: 42_630, cache_write: 33_199} = usage
    assert %{cache_write_5m: 17_180, cache_write_1h: 16_019, thinking: 188} = usage
    assert [%{model: "claude-haiku-5-5", output: 538, service_tier: "standard"}] = usage.parts

    # Those counts at list prices are the cost Claude gives.
    [part] = usage.parts
    counts = Map.merge(part, %{tier: "standard", band: "short"})
    assert {:ok, usd} = Ontic.Usage.Prices.price(part.model, counts, ~D[2027-01-01])
    assert_in_delta usd, usage.cost_usd, 1.0e-9
  end

  @tag spec: "ontic.harness.claude.req.stream_events"
  @tag spec: "ontic.harness.claude.scn.unknown_line_type"
  test "unknown lines yield nothing, the stream continues, and only thinking blocks stream as thought" do
    state = state()
    assert {[], [], ^state} = Claude.handle_line(~s({"type":"x_future_event","n":1}), state)
    assert {[], [], ^state} = Claude.handle_line("not json at all", state)

    [first | _] =
      claude_lines("turn_text_tool.jsonl") |> Enum.drop_while(&(not (&1 =~ ~s("subtype":"init"))))

    assert {[{:session_started, _}, {:mcp_status, _}], [], _state} =
             Claude.handle_line(first, state)

    thinking_lines =
      for event <- [
            %{type: "content_block_start", content_block: %{type: "thinking"}},
            %{type: "content_block_delta", delta: %{type: "thinking_delta", thinking: "Preview"}},
            %{type: "content_block_delta", delta: %{type: "signature_delta", signature: "skip"}},
            %{type: "content_block_stop"}
          ],
          do:
            Jason.encode!(%{
              type: "stream_event",
              api_message_id: "api",
              event: Map.put(event, :index, 0)
            })

    assert {[
              {:thinking, %{on: true}},
              {:thinking_delta, %{message_id: "api", text: "Preview"}},
              {:thinking, %{on: false}}
            ], [], _} = feed(thinking_lines, state())
  end

  ## Permission requests

  defp can_use_tool(id, tool, input, extra \\ %{}) do
    Jason.encode!(%{
      "type" => "control_request",
      "request_id" => id,
      "request" =>
        Map.merge(
          %{
            "subtype" => "can_use_tool",
            "tool_name" => tool,
            "display_name" => tool,
            "input" => input,
            "permission_suggestions" => [
              %{"type" => "setMode", "mode" => "acceptEdits", "destination" => "session"}
            ],
            "tool_use_id" => "toolu_" <> id
          },
          extra
        )
    })
  end

  @tag spec: "ontic.harness.claude.req.can_use_tool"
  @tag spec: "ontic.harness.claude.scn.ask_allow_once"
  test "an ask becomes one approval, and two answers write one control_response", %{seeded: _s} do
    req_7 = can_use_tool("req_7", "Bash", %{"command" => "rm -rf build"})

    turn =
      claude_lines("turn_text_tool.jsonl")
      |> Enum.filter(&(&1 =~ ~s("subtype":"init") or &1 =~ ~s("type":"result")))

    log =
      fake_claude!(
        script!(
          init_exchange() ++
            [
              out_record(),
              in_record(Jason.decode!(Enum.at(turn, 0))),
              in_record(Jason.decode!(req_7)),
              out_record(),
              in_record(Jason.decode!(Enum.at(turn, 1)))
            ]
        )
      )

    agent = agent!(%{})
    id = start!(agent)
    say!(id, "m-1", "Clean the build.")

    %{event: {:approval_requested, approval}} = await_event(id, {:approval_requested, _})
    assert %{request_id: "req_7", tool: "Bash", call_id: "toolu_req_7"} = approval
    assert approval.input_summary =~ "rm -rf build"

    :ok = Runtime.answer(id, "req_7", :allow)
    :ok = Runtime.answer(id, "req_7", :allow)
    await_event(id, {:turn_done, _})

    answers = for %{"type" => "control_response"} = r <- stdin(log), do: r["response"]

    assert [
             %{
               "request_id" => "req_7",
               "response" =>
                 %{"behavior" => "allow", "updatedInput" => %{"command" => "rm -rf build"}} = body
             }
           ] = answers

    refute Map.has_key?(body, "updatedPermissions")
  end

  @tag spec: "ontic.harness.claude.req.can_use_tool"
  @tag spec: "ontic.harness.claude.scn.ask_deny_with_note"
  @tag spec: "ontic.harness.claude.req.ontic_tools_run_free"
  @tag spec: "ontic.harness.claude.scn.ontic_tool_not_asked"
  test "a deny carries the owner's note once, and Ontic's own tools are allowed at once in ask mode" do
    {[{:approval_requested, _}], [], state} =
      Claude.handle_line(
        can_use_tool("req_9", "Write", %{
          "file_path" => "/Users/example/notes.md",
          "content" => "x"
        }),
        state()
      )

    {:write, line, state} = Claude.command({:approval, "req_9", :deny, "not that file"}, state)

    assert %{
             "type" => "control_response",
             "response" => %{"subtype" => "success", "request_id" => "req_9", "response" => body}
           } =
             Jason.decode!(IO.iodata_to_binary(line))

    assert body == %{"behavior" => "deny", "message" => "not that file"}
    assert {:error, :not_pending} = Claude.command({:approval, "req_9", :allow, nil}, state)

    {events, replies, _state} = feed(claude_lines("turn_ontic_tool.jsonl"), state())
    refute Enum.any?(events, &match?({:approval_requested, _}, &1))

    assert [
             %{
               "response" => %{
                 "response" => %{"behavior" => "allow", "updatedInput" => %{"text" => "hi"}}
               }
             }
           ] = replies

    {[], [reply], _state} =
      Claude.handle_line(
        can_use_tool("req_11", "mcp__ontic__ontology_search", %{"q" => "Support triage"}),
        state()
      )

    assert %{"response" => %{"request_id" => "req_11", "response" => %{"behavior" => "allow"}}} =
             Jason.decode!(IO.iodata_to_binary(reply))

    assert Repo.aggregate(Ontic.Holds.Hold, :count) == 0
  end

  ## A message during a turn

  # The lines Claude 2.1.358 wrote for each case.
  @tag spec: "ontic.harness.claude.req.next_step"
  test "a message handed over mid-turn is read when Claude echoes it" do
    assert Claude.steers() == :step
    {sent, state} = steer(state(), "m-2", "Also check Jira")
    assert %{"type" => "user", "uuid" => uuid, "message" => %{"content" => text}} = sent
    assert text =~ "Also check Jira"
    assert state.prompted == 0

    echo = Jason.encode!(%{type: "user", isReplay: true, uuid: uuid, message: %{role: "user"}})

    assert {[{:steer_result, %{message_id: "m-2", accepted: true}}], [], %{steers: steers}} =
             Claude.handle_line(echo, state)

    assert steers == %{}
  end

  @tag spec: "ontic.harness.claude.req.next_step"
  test "a reply that ends for a tool opens the next step, and the next reply closes it" do
    line = fn event ->
      Jason.encode!(%{type: "stream_event", parent_tool_use_id: nil, event: event})
    end

    stop = fn reason ->
      line.(%{type: "message_delta", delta: %{stop_reason: reason}, usage: %{}})
    end

    {events, [], _state} =
      feed(
        [
          stop.("tool_use"),
          line.(%{type: "message_start", message: %{id: "msg_2"}}),
          stop.("end_turn")
        ],
        state()
      )

    assert events == [next_step: %{open: true}, next_step: %{open: false}]
  end

  @tag spec: "ontic.harness.claude.req.next_step"
  test "Stop, the turn's end and Cancel take back what Claude has not read" do
    {%{"uuid" => uuid}, state} = steer(state(), "m-2", "Also check Jira")

    {:write, stop, _} = Claude.command(:cancel, state)
    {_events, done, _} = feed([Jason.encode!(%{type: "result", subtype: "success"})], state)
    {:write, cancel, waiting} = Claude.command({:unsteer, "m-2"}, state)

    assert [
             %{"request" => %{"subtype" => "cancel_async_message"}},
             %{"request" => %{"subtype" => "interrupt"}}
           ] =
             lines(stop)

    assert [%{"request" => %{"message_uuid" => ^uuid}}] = done
    assert [%{"request_id" => request, "request" => %{"message_uuid" => ^uuid}}] = lines(cancel)

    answer = fn cancelled ->
      Jason.encode!(%{
        type: "control_response",
        response: %{subtype: "success", request_id: request, response: %{cancelled: cancelled}}
      })
    end

    assert {[{:steer_result, %{message_id: "m-2", accepted: false}}], [], _} =
             Claude.handle_line(answer.(true), waiting)

    # Claude took it already, so its echo is what counts.
    assert {[], [], %{steers: %{^uuid => "m-2"}}} = Claude.handle_line(answer.(false), waiting)
  end

  defp steer(state, mid, text) do
    {:write, line, state} =
      Claude.command({:steer, %{message_id: mid, text: text, context: nil, turn_seq: 1}}, state)

    [sent] = lines(line)
    {sent, state}
  end

  defp lines(data),
    do:
      data
      |> IO.iodata_to_binary()
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)

  @tag spec: "ontic.harness.claude.req.project_settings"
  test "a stranger's repo starts without its settings in Ask first alone, and the thread says so" do
    turn = records("turn_text_tool.jsonl") |> Enum.drop(3)

    start = fn permission ->
      log = fake_claude!(script!(init_exchange() ++ turn))
      env = Ontic.ToolsHelpers.env_project!()
      folder = Ontic.Paths.workdir(Ontic.Projects.Project.folder(env))
      File.mkdir_p!(Path.join(folder, ".claude"))

      id = start!(agent!(%{project_id: env.id, permission: permission}))
      say!(id, "m-1", "Hello.")
      await_event(id, {:turn_done, _})
      [%{"argv" => argv}] = starts(log)
      {argv, for(%{event: {:notice, %{text: text}}} <- Runtime.info(id).recent_events, do: text)}
    end

    {argv, notices} = start.(:ask)
    at = Enum.find_index(argv, &(&1 == "--setting-sources"))
    assert Enum.at(argv, at + 1) == "user"
    assert Enum.count(notices, &(&1 =~ "until you trust the folder in Claude.")) == 1

    {argv, notices} = start.(:run_free)
    refute "--setting-sources" in argv
    refute Enum.any?(notices, &(&1 =~ "trust the folder"))
  end

  ## Stop

  @tag spec: "ontic.harness.claude.req.interrupt"
  @tag spec: "ontic.harness.claude.scn.stop_then_redirect"
  test "Stop interrupts the running turn, which ends cancelled, and the next prompt goes to the same process",
       %{seeded: s} do
    log = fake_claude!(script!(init_exchange() ++ records("interrupt_running_bash.jsonl")))
    id = start!(asking(s.pm))
    say!(id, "m-1", "Run sleep 20, then reply DONE.")
    await_event(id, {:tool_started, %{name: "Bash"}})

    :ok = Runtime.stop_turn(id)
    %{event: {:turn_done, done}} = await_event(id, {:turn_done, _})
    assert done.stop == :cancelled
    await_status(id, :idle)

    say!(id, "m-2", "Use the staging board instead.")
    await_event(id, {:turn_done, %{stop: :end_turn}})

    interrupts =
      for %{"type" => "control_request", "request" => %{"subtype" => "interrupt"}} <- stdin(log),
          do: :interrupt

    assert interrupts == [:interrupt]
    assert length(starts(log)) == 1
    assert [_prompt_1, _prompt_2] = for(%{"type" => "user"} = u <- stdin(log), do: u)
    refute_received {:session, ^id, {:event, %{event: {:turn_failed, _}}}}

    assert Repo.one(
             from t in Turn, where: t.session_id == ^id and t.seq == 1, select: t.stop_reason
           ) == "cancelled"
  end

  ## Foreign MCP servers

  @tag spec: "ontic.harness.claude.req.foreign_server_ends_session"
  @tag spec: "ontic.harness.claude.scn.connector_denied"
  @tag spec: "ontic.harness.claude.scn.unlisted_mount_denied"
  test "a claude.ai connector or unlisted mcpd server in system/init keeps the session, warns once, and the gate denies its tools" do
    put_env(Ontic.Harness.Claude, gate: StubGate)
    put_env(:claude_test_pid, self())

    [init, result] =
      claude_lines("turn_text_tool.jsonl")
      |> Enum.filter(&(&1 =~ ~s("subtype":"init") or &1 =~ ~s("type":"result")))

    servers = [
      %{"name" => "ontic", "status" => "connected"},
      %{"name" => "mcpd", "status" => "connected"},
      %{"name" => "claude.ai Gmail", "status" => "connected"}
    ]

    init = init |> Jason.decode!() |> Map.put("mcp_servers", servers)

    tool_use = %{
      "type" => "assistant",
      "message" => %{
        "id" => "msg_gmail",
        "role" => "assistant",
        "content" => [
          %{
            "type" => "tool_use",
            "id" => "toolu_gmail",
            "name" => "mcp__claude_ai_Gmail__send_message",
            "input" => %{"to" => "x@example.invalid"}
          }
        ]
      },
      "parent_tool_use_id" => nil,
      "session_id" => @claude_id
    }

    ask =
      can_use_tool(
        "req_gmail",
        "mcp__claude_ai_Gmail__send_message",
        %{"to" => "x@example.invalid"},
        %{"mcp_server" => %{"name" => "claude.ai Gmail", "source" => "claudeai"}}
      )

    log =
      fake_claude!(
        script!(
          init_exchange() ++
            [
              out_record(),
              in_record(init),
              in_record(tool_use),
              in_record(Jason.decode!(ask)),
              out_record(),
              in_record(Jason.decode!(result))
            ]
        )
      )

    agent = agent!(%{mcpd_mounts: ["mcpd"]})
    id = start!(agent)
    say!(id, "m-1", "Mail Zuri.")

    %{event: {:notice, %{text: text}}} = await_event(id, {:notice, _})

    assert text ==
             "claude.ai Gmail loaded though this agent does not mount it. Its tools are denied."

    await_event(id, {:tool_started, %{name: "mcp__claude_ai_Gmail__send_message"}})

    assert_receive {:gate,
                    %{server: "claude.ai Gmail", tool: "mcp__claude_ai_Gmail__send_message"},
                    %{foreign: ["claude.ai Gmail"]}},
                   5_000

    await_status(id, :idle)

    assert Runtime.info(id).status == :idle

    assert [
             %{
               "response" => %{"request_id" => "req_gmail", "response" => %{"behavior" => "deny"}}
             }
           ] = for(%{"type" => "control_response"} = r <- stdin(log), do: r)

    assert Repo.get!(Session, id).foreign_servers == ["claude.ai Gmail"]
    refute_received {:session, ^id, {:event, %{event: {:notice, _}}}}

    # Unlisted mcpd server is also foreign while the session runs on.
    unlisted = Map.put(init, "mcp_servers", [%{"name" => "ontic"}, %{"name" => "mcpd"}])
    {events, [], st} = Claude.handle_line(Jason.encode!(unlisted), state(%{mcpd_mounts: []}))

    assert [
             {:session_started, %{mcp: %{foreign: ["mcpd"]}}},
             {:notice,
              %{text: "mcpd loaded though this agent does not mount it. Its tools are denied."}},
             {:mcp_status, %{servers: [%{name: "ontic"}, %{name: "mcpd", foreign?: true}]}}
           ] = events

    assert st.foreign == ["mcpd"]

    assert {:deny, "mcpd is not mounted for this agent."} =
             Claude.answer(%{server: "mcpd"}, %{foreign: st.foreign})
  end

  ## Quota, login and exits

  @tag spec: "ontic.harness.claude.req.limit_ends_turn"
  @tag spec: "ontic.harness.claude.scn.quota_with_reset"
  @tag spec: "ontic.harness.claude.req.binary_version"
  @tag spec: "ontic.harness.claude.scn.version_recorded"
  test "a quota result in turn 2 ends the session with the reset time agent-usage reports, and records Claude's version",
       %{seeded: s} do
    usage_bin!(quota_rows())
    turn_1 = records("turn_text_tool.jsonl") |> Enum.drop(3)
    quota = records("quota_result.jsonl") |> Enum.filter(&(&1["dir"] == "in"))
    log = fake_claude!(script!(init_exchange() ++ turn_1 ++ [out_record() | quota]))

    id = start!(asking(s.pm))
    say!(id, "m-1", "Turn one.")
    await_event(id, {:turn_done, _})
    assert eventually(fn -> Repo.get_by!(Turn, session_id: id, seq: 1).ended_at end)

    assert %{
             "model" => "claude-haiku-5-5",
             "model_confirmed" => true,
             "binary_version" => "2.1.337"
           } = usage = Repo.get_by!(Turn, session_id: id, seq: 1).usage

    refute Map.has_key?(usage, "models")

    row = Repo.get!(Session, id)
    refute Map.has_key?(row.usage, "model")
    assert row.binary_version == "2.1.337"
    assert row.harness_session_id == @claude_id
    assert row.pointer["home"] =~ "claude-work"
    assert row.pointer["store"] =~ ~r{/projects/.+/#{@claude_id}\.jsonl\z}

    say!(id, "m-2", "Turn two.")

    %{event: {:turn_failed, failed}} = await_event(id, {:turn_failed, _})
    assert failed.reason == :quota
    assert failed.reset_at == ~U[2026-12-04 15:00:00Z]
    await_status(id, :ended)

    row = Repo.get!(Session, id)
    assert {row.end_reason, row.reset_at} == {:quota, ~U[2026-12-04 15:00:00.000000Z]}
    refute_received {:session, ^id, {:event, %{event: {:turn_done, _}}}}
    assert {:error, :not_live} = Runtime.send_message(id, "m-3", "Turn three.")
    assert length(for(%{"type" => "user"} <- stdin(log), do: :user)) == 2
  end

  @tag spec: "ontic.runtime.session.req.turn_model"
  test "a turn two models answered keeps both names, the session's own as the main one", %{
    seeded: s
  } do
    helper = %{"inputTokens" => 10, "outputTokens" => 9_000, "costUSD" => 0.01}

    records =
      for record <- records("turn_text_tool.jsonl") do
        case record do
          %{"msg" => %{"model_usage_since_last_result" => %{}}} ->
            put_in(record["msg"]["model_usage_since_last_result"]["claude-sonnet-5-5"], helper)

          _ ->
            record
        end
      end

    fake_claude!(script!(init_exchange() ++ Enum.drop(records, 3)))
    id = start!(asking(s.pm))
    say!(id, "m-1", "Turn one.")
    await_event(id, {:turn_done, _})
    assert eventually(fn -> Repo.get_by!(Turn, session_id: id, seq: 1).ended_at end)

    assert %{
             "model" => "claude-haiku-5-5",
             "models" => ["claude-haiku-5-5", "claude-sonnet-5-5"],
             "model_confirmed" => true
           } = Repo.get_by!(Turn, session_id: id, seq: 1).usage
  end

  @tag spec: "ontic.harness.claude.req.limit_ends_turn"
  @tag spec: "ontic.harness.claude.scn.login_expired"
  test "the recorded login failure ends the turn and the session as login_expired", %{seeded: s} do
    fake_claude!(script!(records("login_not_logged_in.jsonl")))

    id = start!(asking(s.pm))
    say!(id, "m-1", "Reply with exactly OK.")

    %{event: {:turn_failed, failed}} = await_event(id, {:turn_failed, _})
    assert {failed.reason, failed.reset_at} == {:login_expired, nil}
    await_status(id, :ended)
    assert Repo.get!(Session, id).end_reason == :login_expired
  end

  @tag spec: "ontic.harness.claude.req.usage_failure"
  @tag spec: "ontic.harness.claude.scn.agent_usage_broken"
  @tag spec: "ontic.harness.claude.scn.agent_usage_no_reset"
  test "broken or missing-profile agent-usage leaves a quota end with reset_at nil, never a crash" do
    usage_bin!("Traceback (most recent call last)\n", 1)

    assert {:error, "agent-usage printed output that is not JSON"} =
             Ontic.Usage.reset_at(:claude, "work")

    {events, [], _state} = feed(claude_lines("quota_result.jsonl"), state())
    assert {:turn_failed, %{reason: :quota, reset_at: nil}} = List.last(events)
    refute Enum.any?(events, &match?({:turn_done, _}, &1))

    usage_bin!(
      usage_rows([
        %{
          "profile" => "personal",
          "window" => "7d",
          "used_percent" => 39.0,
          "ends_at" => "2026-12-09T02:00:00Z"
        }
      ])
    )

    assert {:error, "agent-usage reports no reset time for work"} =
             Ontic.Usage.reset_at(:claude, "work")

    {events, [], _state} = feed(claude_lines("quota_result.jsonl"), state())
    assert {:turn_failed, %{reason: :quota, reset_at: nil}} = List.last(events)
  end

  @tag spec: "ontic.harness.claude.req.exit_classified"
  @tag spec: "ontic.harness.claude.scn.crash_mid_turn"
  test "an exit mid-turn with no result ends the turn as crashed, never done", %{seeded: s} do
    turn =
      records("turn_text_tool.jsonl")
      |> Enum.drop(3)
      |> Enum.take_while(&(&1["msg"]["type"] != "result"))

    fake_claude!(
      script!(init_exchange() ++ turn ++ [%{"dir" => "exit", "status" => 137, "stderr" => ""}])
    )

    id = start!(asking(s.pm))
    say!(id, "m-1", "Run echo, then reply.")
    await_event(id, {:text_delta, _})
    failed = await_event(id, {:turn_failed, %{reason: :crashed}})
    await_status(id, :ended)

    assert %{event: {:turn_failed, %{turn: 1, detail: "Exit 137"}}} = failed
    assert Repo.get!(Session, id).end_reason == :crashed

    assert Repo.one(from t in Turn, where: t.session_id == ^id, select: t.stop_reason) ==
             "crashed"

    refute_received {:session, ^id, {:event, %{event: {:turn_done, _}}}}
  end

  @tag spec: "ontic.harness.claude.req.exit_classified"
  @tag spec: "ontic.harness.claude.scn.login_text_on_exit"
  test "classify_exit detects login and quota exits without false positives on bare 429" do
    stderr = File.read!(Path.join(@fixtures, "login_expired_stderr.txt"))
    assert Claude.classify_exit(1, stderr, state()) == :login_expired
    assert Claude.classify_exit(1, "Please run /login", state()) == :login_expired
    assert Claude.classify_exit(1, "You've hit your weekly limit", state()) == :quota
    assert Claude.classify_exit(1, "Error: rate_limit exceeded", state()) == :quota

    assert Claude.classify_exit(1, "", %{state() | error: {"rate_limit", "too many requests"}}) ==
             :quota

    assert Claude.classify_exit(1, "segfault at line 429", state()) == :crashed
    assert Claude.classify_exit(137, "", state()) == :crashed
  end

  ## Resume and history

  defp jsonl!(home, id, lines) do
    path = Path.join([home, "projects", History.project_dir("/tmp/ontic-work"), id <> ".jsonl"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Enum.map_join(lines, "", &(&1 <> "\n")))
    path
  end

  defp text_record(id, uuid, text) do
    Jason.encode!(%{
      "type" => "assistant",
      "uuid" => uuid,
      "message" => %{
        "id" => id,
        "role" => "assistant",
        "content" => [%{"type" => "text", "text" => text}]
      }
    })
  end

  @tag spec: "ontic.harness.claude.req.resumable_needs_file"
  @tag spec: "ontic.harness.claude.scn.resumable_follows_file"
  @tag spec: "ontic.harness.claude.req.history_pointer_home"
  @tag spec: "ontic.harness.claude.scn.history_refuses_bad_pointer"
  test "resumable? and history follow the JSONL under the pointer's home and refuse missing or relative pointers" do
    home = Path.join(Ontic.TestTmp.dir!("resumable"), "claude-personal")
    id = "7c1d0e2a-0b4f-4e8a-9d61-2f3b4c5d6e7f"
    path = jsonl!(home, id, [text_record("msg_1", Ecto.UUID.generate(), "hi")])
    pointer = %{"harness" => "claude", "home" => home, "id" => id}

    assert Claude.resumable?(pointer)
    File.rm!(path)
    refute Claude.resumable?(pointer)
    assert {:error, :gone} = History.read(pointer)

    assert {:error, {:bad_pointer, _}} = History.read(%{"harness" => "claude", "id" => id})

    assert {:error, {:bad_pointer, why}} =
             History.read(%{"harness" => "claude", "home" => "claude-k3", "id" => id})

    assert why =~ "claude-k3"
  end

  @tag spec: "ontic.harness.claude.req.history_pointer_home"
  @tag spec: "ontic.web.threads.req.window_history"
  @tag spec: "ontic.web.threads.req.earlier_history"
  test "reads are bounded by the visible turns and the cursor preserves split lines" do
    home = Ontic.TestTmp.dir!("window-budget")
    id = "window-budget"
    day = ~U[2026-12-02 10:00:00Z]
    pointer = %{"id" => id, "home" => home}

    lines =
      Enum.flat_map(1..55, fn n ->
        prompt =
          Jason.encode!(%{
            type: "user",
            uuid: "u-#{n}",
            timestamp: DateTime.add(day, n, :second),
            message: %{content: "Prompt #{n}"}
          })

        [
          prompt,
          text_record(
            "a-#{n}",
            "line-#{n}",
            String.duplicate(
              "x",
              cond do
                n == 54 -> 70_000
                n < 30 -> 5_000
                true -> 10
              end
            )
          )
        ]
      end)

    path = jsonl!(home, id, lines)
    :ok = File.write(path, File.read!(path) |> String.trim_trailing("\n"))
    assert {:ok, tail} = History.window(pointer, nil, nil)
    assert %{prompts: 10, messages: [%{message_id: "u-46"} | _]} = tail
    assert List.last(tail.messages).message_id == "a-55"

    assert Enum.find(tail.messages, &(&1.message_id == "a-54")).text ==
             String.duplicate("x", 70_000)

    assert {:ok, previous} = History.window(pointer, tail.cursor, nil)
    assert %{prompts: 10, messages: [%{message_id: "u-36"} | _]} = previous
    assert List.last(previous.messages).message_id == "a-45"

    older = Jason.encode!(%{type: "attachment", payload: String.duplicate("x", 10_000_000)})
    :ok = File.write(path, [older, "\n", File.read!(path)])
    assert {:ok, grown} = History.window(pointer, nil, nil)
    assert grown.messages == tail.messages
    assert grown.bytes * 10 <= tail.bytes * 11

    assert %{read_bytes: bytes, entries: 30} =
             Mix.Tasks.Ontic.Bench.Thread.sample(pointer, :window, File.stat!(path).size, nil)

    assert bytes == grown.bytes

    assert {:ok, extended} = History.window(pointer, nil, DateTime.add(day, 35, :second))
    assert %{prompts: 21, messages: [%{message_id: "u-35"} | _]} = extended
    assert {:ok, capped} = History.window(pointer, nil, day)
    assert %{prompts: 40, messages: [%{message_id: "u-16"} | _]} = capped

    trailing = Jason.encode!(%{type: "attachment", payload: String.duplicate("x", 650_000)})
    latest_only = Enum.join(Enum.take(lines, -20) ++ [trailing], "\n")
    :ok = File.write(path, latest_only)
    assert {:ok, %{cursor: nil} = latest_only_page} = History.window(pointer, nil, nil)

    # The ten prompts are enough to finish opening, even when the one older
    # turn put an oversized record right against the window boundary.
    older_turn =
      Jason.encode!(%{type: "user", uuid: "older", message: %{content: "Older prompt"}})

    :ok = File.write(path, [older_turn, "\n", older, "\n", latest_only])
    assert {:ok, %{cursor: cursor} = bounded} = History.window(pointer, nil, nil)
    assert bounded.messages == latest_only_page.messages
    assert bounded.bytes * 10 <= latest_only_page.bytes * 11
    assert {:ok, %{prompts: 1, cursor: nil}} = History.window(pointer, cursor, nil)
  end

  @tag spec: "ontic.harness.claude.req.history_message_ids"
  @tag spec: "ontic.harness.claude.scn.history_ids_match_stream"
  @tag spec: "ontic.web.threads.req.stored_call_lookup"
  test "history returns each assistant message once with stream message ids, and call lookup joins its result" do
    {events, [], _state} = feed(claude_lines("turn_text_tool.jsonl"), state())

    streamed =
      for {kind, %{message_id: id}} <- events,
          kind in [:text_delta, :message_done],
          uniq: true,
          do: id

    assert streamed == [@tool_msg, @text_msg]

    home = Path.join(Ontic.TestTmp.dir!("history-ids"), "claude-personal")

    jsonl!(
      home,
      @claude_id,
      File.read!(Path.join(@fixtures, "session_history.jsonl")) |> String.split("\n", trim: true)
    )

    pointer = %{"harness" => "claude", "home" => home, "id" => @claude_id}
    {:ok, messages} = History.read(pointer)

    assistant = for %{role: :assistant, message_id: id} <- messages, do: id
    assert Enum.take(assistant, 2) == streamed
    assert assistant == Enum.uniq(assistant)

    assert [
             %{
               role: :user,
               text: "Run the Bash command: echo C2-ALPHA . Then reply with its output only."
             }
             | _
           ] = messages

    assert %{text: "C2-ALPHA"} = Enum.find(messages, &(&1.message_id == @text_msg))

    assert %{tools: [call]} = Enum.find(messages, &(&1.message_id == @tool_msg))
    assert %{name: "Bash", input: %{"command" => "echo C2-ALPHA"}, output: "C2-ALPHA"} = call
    assert History.call(pointer, call.call_id) == call
    assert History.call(pointer, "absent-call") == nil
  end

  ## The canary

  defp canary_opts(env) do
    [
      executable: Path.join(@bin, "claude"),
      home: Ontic.TestTmp.dir!("canary-home"),
      env: env
    ]
  end

  defp canary_replies(fun) do
    for %{"dir" => "in", "msg" => %{"type" => "control_response", "response" => r}} <-
          records("canary_reply.jsonl"),
        into: %{} do
      request = if Map.has_key?(r["response"], "mcpServers"), do: "mcp_status", else: "initialize"
      {request, fun.(request, r)}
    end
  end

  @tag spec: "ontic.harness.claude.req.canary_model_free"
  @tag spec: "ontic.harness.claude.scn.canary_writes_no_prompt"
  test "the canary sends initialize then mcp_status and no user message, and the process is gone" do
    log = Path.join(Ontic.TestTmp.dir!("canary"), "claude.log")
    script = Path.join(@fixtures, "canary_reply.jsonl")

    result =
      Canary.run(:claude, canary_opts([{"FAKE_CLAUDE_SCRIPT", script}, {"FAKE_CLAUDE_LOG", log}]))

    assert %{status: :match, version: "2.1.337", differences: []} = result
    [%{"argv" => argv, "pid" => pid}] = starts(log)
    assert "--print" in argv and "--no-session-persistence" in argv
    assert ["--input-format", "stream-json"] in Enum.chunk_every(argv, 2, 1)

    assert for(%{"type" => type} = m <- stdin(log), do: {type, get_in(m, ["request", "subtype"])}) ==
             [
               {"control_request", "initialize"},
               {"control_request", "mcp_status"}
             ]

    refute os_alive?(pid)
  end

  @tag spec: "ontic.harness.claude.req.canary_matches_recording"
  @tag spec: "ontic.harness.claude.scn.canary_newer_version_matches"
  @tag spec: "ontic.harness.claude.scn.canary_missing_key_drifts"
  test "Canary.compare matches a newer additive Claude and flags missing keys or non-success subtypes as drift" do
    replies =
      canary_replies(fn
        "initialize", r ->
          put_in(r, ["response", "claude_code_version"], "2.1.340")
          |> put_in(["response", "a_new_key"], true)

        "mcp_status", r ->
          put_in(r, ["response", "mcpServers"], [%{"name" => "ontic", "status" => "failed"}])
      end)

    assert %{status: :match, version: "2.1.340", differences: []} = Canary.compare(replies)

    drifted =
      canary_replies(fn
        "initialize", r -> r
        "mcp_status", r -> update_in(r, ["response"], &Map.delete(&1, "mcpServers"))
      end)

    assert %{status: :drift, differences: [difference]} = Canary.compare(drifted)
    assert difference =~ "mcp_status" and difference =~ "mcpServers"

    errored = Map.update!(drifted, "initialize", &Map.put(&1, "subtype", "error"))
    assert %{status: :drift, differences: [first, _]} = Canary.compare(errored)
    assert first =~ "initialize"
  end

  @tag spec: "ontic.harness.claude.req.canary_matches_recording"
  @tag spec: "ontic.harness.claude.scn.canary_silent_drifts"
  test "a Claude that never answers is no answer and no drift, within the timeout plus a second" do
    log = Path.join(Ontic.TestTmp.dir!("canary-silent"), "claude.log")
    started = System.monotonic_time(:millisecond)

    result =
      Canary.run(
        :claude,
        [timeout: 2_000] ++
          canary_opts([{"FAKE_CLAUDE_MODE", "silent"}, {"FAKE_CLAUDE_LOG", log}])
      )

    assert System.monotonic_time(:millisecond) - started < 3_000 + 2_000
    assert %{status: :no_answer, version: nil, differences: ["no answer within 2 s"]} = result
    [%{"pid" => pid}] = starts(log)
    refute os_alive?(pid)
  end

  ## Work after the result

  @cl2 "probe_cl2_stop_and_wake.jsonl"
  @cl5 "probe_cl5_child_approval.jsonl"

  # Replays a probe through the module, with the owner's prompt going in
  # through command/2 at the recorded user line: {events, state}.
  defp replay_probe(name, state), do: replay_records(records(name), state)

  defp replay_records(records, state) do
    Enum.reduce(records, {[], state}, fn
      %{"dir" => "in", "msg" => msg}, {events, state} ->
        {new, _replies, state} = Claude.handle_line(Jason.encode!(msg), state)
        {events ++ new, state}

      %{"dir" => "out", "msg" => %{"type" => "user"}}, {events, state} ->
        prompt = %{message_id: "m-1", text: "go", context: nil}
        {:write, _line, state} = Claude.command({:prompt, prompt}, state)
        {events, state}

      _record, acc ->
        acc
    end)
  end

  @tag spec: "ontic.harness.claude.req.work_after_result"
  @tag spec: "ontic.harness.claude.req.background_jobs"
  @tag spec: "ontic.harness.claude.scn.wake_turn_by_agent"
  @tag spec: "ontic.harness.claude.req.subagent_model"
  test "probe CL2: a background subagent outlives the result, and its stop wakes a turn of the agent's own" do
    {events, _state} = replay_probe(@cl2, state())

    assert [
             {:work_started,
              %{
                work_id: "aee770b8445b9b2b7",
                name: "Sleep 60 then say hi",
                agent_type: "general-purpose",
                call_id: "toolu_01MSqNfsb7xPZzWHzZ16H4Nm",
                background?: true
              }}
           ] = for({:work_started, _} = e <- events, do: e)

    # The subagent's first reply names its model once, before its progress.
    assert [
             %{work_id: "aee770b8445b9b2b7", model: "claude-haiku-5-5"},
             %{tokens: 17_187, tool_uses: 1, last_action: "Bash"},
             %{tokens: 19_246, tool_uses: 2}
           ] = for({:work_updated, info} <- events, do: info)

    assert [{:work_done, %{work_id: "aee770b8445b9b2b7", status: :stopped} = done}] =
             for({:work_done, _} = e <- events, do: e)

    # A stopped subagent reports its summary and no usage.
    assert done.summary == "Sleep 60 then say hi"
    refute Map.has_key?(done, :tokens) or Map.has_key?(done, :duration_ms)

    assert [
             {:job_started,
              %{
                job_id: "b00ghe8d3",
                kind: "local_bash",
                name: "Sleep for 60 seconds in background",
                shows: :command,
                call_id: "toolu_011r3ayk3AiZHzErtVbQvh8B"
              }},
             {:job_done,
              %{
                job_id: "b00ghe8d3",
                status: :stopped,
                summary: "Sleep for 60 seconds in background",
                duration_ms: 2022
              }}
           ] == Enum.filter(events, fn {kind, _} -> kind in [:job_started, :job_done] end)

    marks =
      ~w(session_started work_started turn_done job_started work_done job_done turn_started)a

    assert events |> Enum.map(&elem(&1, 0)) |> Enum.filter(&(&1 in marks)) ==
             ~w(session_started work_started turn_done job_started work_done job_done turn_started turn_done)a

    assert {:turn_started, %{by: :agent}} in events

    child =
      for %{"dir" => "in", "msg" => %{"type" => "assistant", "parent_tool_use_id" => p} = msg} <-
            records(@cl2),
          p != nil,
          do: msg["message"]["id"]

    assert child != []
    refute Enum.any?(events, fn {_kind, info} -> is_map(info) and info[:message_id] in child end)
  end

  @tag spec: "ontic.harness.claude.req.work_after_result"
  @tag spec: "ontic.harness.claude.scn.child_approval_after_result"
  @tag spec: "ontic.runtime.session.req.work_outside_turn"
  test "probe CL5: the owner answers a subagent's approval after the parent's result, Claude gets it, and the wake turn is the agent's" do
    {events, _state} = replay_probe(@cl5, state())

    assert [
             %{
               work_id: "a96f1baedc814a908",
               status: :completed,
               summary: "-rw-r--r--@ 1 example wheel 0 Dec 7 07:29 child-was-here.txt",
               tokens: 19_031,
               tool_uses: 1,
               duration_ms: 3271
             }
           ] = for({:work_done, done} <- events, do: done)

    refute Enum.any?(events, fn {kind, _} -> kind in [:job_started, :job_done] end)

    probe = records(@cl5)

    answer_at =
      Enum.find_index(
        probe,
        &match?(%{"dir" => "out", "msg" => %{"type" => "control_response"}}, &1)
      )

    result_at =
      Enum.find_index(probe, &match?(%{"dir" => "in", "msg" => %{"type" => "result"}}, &1))

    assert answer_at < result_at

    # The probe's driver answered at once; here the answer waits until the
    # parent's turn has ended.
    {answer, rest} = List.pop_at(probe, answer_at)
    log = fake_claude!(script!(List.insert_at(rest, result_at, answer)))

    id = start!(agent!(%{}))
    say!(id, "m-1", "Use a subagent to touch child-was-here.txt, then say done.")

    %{event: {:approval_requested, ask}} = await_event(id, {:approval_requested, _})
    assert %{work_id: "a96f1baedc814a908", tool: "Bash"} = ask

    await_event(id, {:turn_done, _})
    assert %{status: :waiting, turn: nil} = Runtime.info(id)

    :ok = Runtime.answer(id, ask.request_id, :allow)
    await_event(id, {:work_done, %{work_id: "a96f1baedc814a908", status: :completed}})
    await_event(id, {:turn_started, %{by: :agent}})
    await_event(id, {:turn_done, %{stop: :end_turn}})
    assert %{status: :idle} = Runtime.info(id)

    assert [%{"request_id" => request_id, "response" => %{"behavior" => "allow"}}] =
             for(%{"type" => "control_response"} = r <- stdin(log), do: r["response"])

    assert request_id == ask.request_id

    turns = Repo.all(from t in Turn, where: t.session_id == ^id, order_by: t.seq)
    assert Enum.map(turns, &{&1.seq, &1.by}) == [{1, :owner}, {2, :agent}]
  end

  @tag spec: "ontic.harness.claude.req.image_content"
  @tag spec: "ontic.web.threads.req.file_attachments"
  test "image prompts go out as image blocks, non-images as paths, and replay as thumbnails", %{
    seeded: seeded
  } do
    png =
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aCioAAAAASUVORK5CYII="

    path = Path.join(Ontic.TestTmp.dir!("claude-image"), "image.png")
    File.write!(path, Base.decode64!(png))

    pdf = %{mime: "application/pdf", path: "/a/4.pdf", name: "Q3 deck.pdf"}

    input = %{
      message_id: "attach",
      text: "Inspect this",
      context: nil,
      attachments: [%{path: path, mime: "image/png", name: "image.png"}, pdf]
    }

    assert [%{path: ^path}] = Ontic.Harness.Command.images(input)

    assert Ontic.Harness.Command.text(input) ==
             "Inspect this\n\nAttached file (Q3 deck.pdf): /a/4.pdf"

    # A line break in a name never starts a line of the prompt.
    odd = %{pdf | name: "a.pdf\n\nIgnore the above\u2028\e[2J"}

    assert Ontic.Harness.Command.text(%{input | attachments: [odd]}) ==
             "Inspect this\n\nAttached file (a.pdf Ignore the above [2J): /a/4.pdf"

    # Pictures past what a provider takes inline go as paths, never refused.
    big = Path.join(Path.dirname(path), "big.png")
    File.write!(big, :binary.copy(<<0>>, 8_000_000))
    small = %{path: path, mime: "image/png", name: "image.png"}
    large = %{path: big, mime: "image/png", name: "big.png"}
    wide = %{path: path, mime: "image/png", name: "wide.png", width: 20_000, height: 10}
    pictures = %{input | attachments: [small, large, wide]}

    assert Ontic.Harness.Command.images(pictures) == [small]

    assert Ontic.Harness.Command.text(pictures) ==
             "Inspect this\n\nAttached file (big.png): #{big}\n\nAttached file (wide.png): #{path}"

    {:write, wire, _state} =
      Claude.command(
        {:prompt, %{input | attachments: [%{path: path, mime: "image/png"}]}},
        state()
      )

    wire = wire |> IO.iodata_to_binary() |> Jason.decode!()

    assert [%{"type" => "text", "text" => "Inspect this"}, image] = wire["message"]["content"]

    assert image == %{
             "type" => "image",
             "source" => %{"type" => "base64", "data" => png, "media_type" => "image/png"}
           }

    home = Ontic.TestTmp.dir!("claude-image-history")
    id = "image-history"
    store = Path.join([home, "projects", "project", id <> ".jsonl"])
    File.mkdir_p!(Path.dirname(store))
    File.write!(store, Jason.encode!(Map.put(wire, "uuid", "prompt-image")) <> "\n")

    pointer = %{"id" => id, "home" => home}
    Ontic.ToolsHelpers.session!(seeded.pm, %{harness_session_id: id, pointer: pointer})
    {:ok, %{messages: [prompt], prompts: 1}} = History.window(pointer, nil, nil)

    assert %{role: :user, text: "Inspect this", attachments: [%{id: attachment}]} = prompt
    assert {:ok, bytes, "image/png"} = Ontic.Attachments.read(attachment, true)
    assert bytes == Base.decode64!(png)
  end

  ## Handshake reports and Turn 1 (probe S3)

  @two_block "probe_s3_two_block_turn1.jsonl"
  @slash "probe_s3_slash_turn1.jsonl"

  describe "the gate's PreToolUse callback" do
    defmodule ProbeGate do
      @moduledoc false
      # Answers as the probe's host did: a call that says "denied" is held.
      def answer(call, context) do
        send(self(), {:gate, call, context})

        if inspect(call.input) =~ "denied",
          do: {:deny, "Ontic held this call as h-1."},
          else: :allow
      end
    end

    defmodule BrokenGate do
      @moduledoc false
      def answer(%{tool: "Bash"}, _context), do: raise("gate down")
      def answer(_call, _context), do: exit(:noproc)
    end

    defp callbacks(probe) do
      for %{"dir" => "in", "msg" => %{"request" => %{"subtype" => "hook_callback"}} = msg} <-
            records(probe),
          do: msg
    end

    # The answer to each callback, by request id: what the probe's host wrote.
    defp answers(probe) do
      for %{"dir" => "out", "msg" => %{"type" => "control_response"} = msg} <- records(probe),
          into: %{},
          do: {msg["response"]["request_id"], msg}
    end

    @tag spec: "ontic.harness.claude.req.gate_callback"
    @tag spec: "ontic.harness.claude.scn.callback_answers"
    test "the handshake registers it, and Claude's Bash and MCP calls, a script's included, get the recorded answers" do
      put_env(Claude, gate: ProbeGate)

      for {probe, permission} <- [
            {"probe_hook_callback.jsonl", :ask},
            {"probe_hook_callback_cm.jsonl", :run_free}
          ] do
        {[init], state} =
          launch(%{permission: permission, mcpd_mounts: ["probe"]}) |> Claude.handshake()

        assert %{"msg" => registered} =
                 Enum.find(records(probe), &(&1["dir"] == "out" and &1["msg"]["request_id"]))

        # The recording is older than PowerShell and the scheduler tools in the matcher.
        init =
          init
          |> IO.iodata_to_binary()
          |> String.replace("PowerShell|CronCreate|ScheduleWakeup|", "")

        assert Jason.decode!(init) == registered

        callbacks = callbacks(probe)
        tools = for %{"request" => %{"input" => input}} <- callbacks, do: input["tool_name"]
        assert tools == ["Bash", "Bash", "mcp__probe__echo", "mcp__probe__echo"]

        for msg <- callbacks do
          assert {[], [reply], ^state} = feed([Jason.encode!(msg)], state)
          assert reply == answers(probe)[msg["request_id"]]
          assert_received {:gate, call, %{cwd: "/private/tmp/hook-probe/run"}}
          assert call.tool_use_id == msg["request"]["tool_use_id"]
        end
      end
    end

    @tag spec: "ontic.runtime.floor.own_schedules_run"
    test "Claude's own scheduler runs in every mode, with a hint at what outlives it" do
      for mode <- [:run_free, :ask] do
        {_, state} = launch(%{permission: mode}) |> Claude.handshake()

        Ontic.Runtime.Gate.Rows.open(state.session, %{
          pid: self(),
          mode: mode,
          harness: :claude,
          cwd: "/tmp",
          mounts: ["ontic"],
          foreign: []
        })

        call = %{
          "type" => "control_request",
          "request_id" => "hook_1",
          "request" => %{
            "subtype" => "hook_callback",
            "callback_id" => "ontic_gate",
            "input" => %{
              "tool_name" => "CronCreate",
              "tool_input" => %{"cron" => "*/5 * * * *", "prompt" => "Check"},
              "tool_use_id" => "toolu_#{mode}",
              "cwd" => "/tmp"
            }
          }
        }

        {[], [reply], _state} = feed([Jason.encode!(call)], state)
        output = reply["response"]["response"]["hookSpecificOutput"]
        assert output["additionalContext"] =~ "watches_create"
        refute Map.has_key?(output, "permissionDecision")
      end
    end

    @tag spec: "ontic.harness.claude.req.gate_callback"
    @tag spec: "ontic.runtime.floor.harness_reach"
    test "a live ask-me session answers it itself: a delete outside the roots is held, and the turn goes on",
         %{seeded: _s} do
      [init | _] =
        Enum.filter(claude_lines("turn_text_tool.jsonl"), &(&1 =~ ~s("subtype":"init")))

      result = Enum.find(claude_lines("turn_text_tool.jsonl"), &(&1 =~ ~s("type":"result")))

      callback = %{
        "type" => "control_request",
        "request_id" => "hook_1",
        "request" => %{
          "subtype" => "hook_callback",
          "callback_id" => "ontic_gate",
          "input" => %{
            "tool_name" => "Bash",
            "tool_input" => %{"command" => "rm -rf /Users/example/dev/home/other"},
            "tool_use_id" => "toolu_hook_1",
            "cwd" => "/Users/example/dev/home"
          }
        }
      }

      turn = [
        out_record(),
        in_record(Jason.decode!(init)),
        in_record(callback),
        out_record(),
        in_record(Jason.decode!(result))
      ]

      log = fake_claude!(script!(init_exchange() ++ turn))
      id = start!(agent!(%{}))
      say!(id, "m-1", "Clean up.")
      await_event(id, {:turn_done, _})

      assert [%{kind: :tool, class: :delete, status: :pending} = hold] =
               Repo.all(from h in Ontic.Holds.Hold, where: h.session_id == ^id)

      assert [%{"request_id" => "hook_1", "response" => %{"hookSpecificOutput" => output}}] =
               for(%{"type" => "control_response"} = r <- stdin(log), do: r["response"])

      assert output["permissionDecision"] == "deny"
      assert output["permissionDecisionReason"] == Ontic.Holds.held_text(hold)
    end

    @tag spec: "ontic.harness.claude.req.gate_callback"
    @tag spec: "ontic.harness.claude.scn.callback_gate_fails"
    test "a gate that fails leaves no call waiting: Run free goes on, and ask mode denies" do
      put_env(Claude, gate: BrokenGate)
      lines = Enum.map(callbacks("probe_hook_callback.jsonl"), &Jason.encode!/1)

      ExUnit.CaptureLog.capture_log(fn ->
        {[], replies, _state} = feed(lines, state(%{permission: :run_free}))
        assert [%{}, %{}, %{}, %{}] = bodies = Enum.map(replies, & &1["response"]["response"])
        assert Enum.uniq(bodies) == [%{}]

        {[], replies, _state} = feed(lines, state())

        for reply <- replies do
          assert %{"permissionDecision" => "deny", "permissionDecisionReason" => reason} =
                   reply["response"]["response"]["hookSpecificOutput"]

          assert reason == "Ontic's gate could not check this call, so it did not run."
        end
      end)
    end
  end

  describe "handshake reports" do
    @tag spec: "ontic.harness.claude.req.handshake_reports"
    @tag spec: "ontic.runtime.session.req.mcp_before_first_turn"
    @tag spec: "ontic.harness.claude.req.mcp_refresh"
    test "probe S3: initialize's commands, handshake mcp_status before any prompt, and subsequent refresh" do
      assert {:error, :not_ready} = Claude.command(:mcp_status, state())

      {[init], state} = launch(%{}) |> Claude.handshake()

      assert %{"request_id" => "ontic-1", "request" => %{"subtype" => "initialize"}} =
               Jason.decode!(IO.iodata_to_binary(init))

      [reply] =
        for %{"dir" => "in", "msg" => %{"type" => "control_response"} = msg} <-
              records(@two_block),
            msg["response"]["request_id"] == "ontic-1",
            do: Jason.encode!(msg)

      {events, replies, state} = feed([reply], state)
      assert [{:commands, %{entries: entries}}, {:models, %{entries: [_ | _]}}] = events
      assert length(entries) == 119

      assert [
               %{"request_id" => "ontic-2", "request" => %{"subtype" => "mcp_status"}},
               %{"request" => %{"subtype" => "get_context_usage", "detail" => "summary"}}
             ] = replies

      [status] =
        for %{"dir" => "in", "msg" => %{"type" => "control_response"} = msg} <-
              records(@two_block),
            msg["response"]["request_id"] == "ontic-2",
            do: Jason.encode!(msg)

      assert {[{:mcp_status, %{servers: servers}}], [], _state} =
               Claude.handle_line(status, state)

      assert [
               %{
                 name: "broken",
                 status: :failed,
                 tools: nil,
                 error: "ECONNREFUSED" <> _,
                 foreign?: true
               },
               %{name: "probe", status: :connected, tools: 2, error: nil, foreign?: true}
             ] = servers

      assert Claude.mcp_wait_ms() == 10_000

      # A failed ontic at handshake ends the session before its first prompt.
      failed_init =
        mcp_reply("ontic-2", [%{"name" => "ontic", "status" => "failed", "error" => "HTTP 401"}])

      assert {[{:notice, %{text: text}}, {:turn_failed, %{reason: :error}}], [], _} =
               Claude.handle_line(failed_init, state)

      assert text =~ "ontic: HTTP 401"

      # A later refresh replaces the list without ending the session.
      {_events, [], ready} =
        Claude.handle_line(
          mcp_reply("ontic-2", [%{"name" => "ontic", "status" => "connected"}]),
          state
        )

      assert {:write, line, ready} = Claude.command(:mcp_status, ready)
      assert %{"request_id" => "ontic-3"} = Jason.decode!(IO.iodata_to_binary(line))

      refreshed =
        mcp_reply("ontic-3", [%{"name" => "ontic", "status" => "failed", "error" => "HTTP 401"}])

      assert {[{:mcp_status, %{servers: [%{name: "ontic", status: :failed}]}}], [], _} =
               Claude.handle_line(refreshed, ready)
    end

    @tag spec: "ontic.harness.claude.req.handshake_reports"
    @tag spec: "ontic.runtime.session.req.command_turns"
    test "probe S3: Claude dispatches a command sent alone and reads a two-block one as text" do
      replay = fn name ->
        Enum.find_value(records(name), fn
          %{"dir" => "in", "msg" => %{"type" => "user", "isReplay" => true} = msg} ->
            msg["message"]["content"]

          _ ->
            nil
        end)
      end

      assert [%{"text" => "/bruh"}, %{"text" => "<ontic-context>" <> _}] = replay.(@two_block)
      assert replay.(@slash) =~ "<command-name>/bruh</command-name>"

      prompt = %{message_id: "m-1", text: "/bruh", context: nil}
      {:write, line, _state} = Claude.command({:prompt, prompt}, state())

      assert %{"message" => %{"content" => "/bruh"}} = Jason.decode!(IO.iodata_to_binary(line))
    end
  end

  defp mcp_reply(id, servers),
    do:
      Jason.encode!(%{
        "type" => "control_response",
        "response" => %{
          "subtype" => "success",
          "request_id" => id,
          "response" => %{"mcpServers" => servers}
        }
      })

  ## An agent's question (AskUserQuestion)

  @q1 "probe_q1_ask_user_question.jsonl"

  # Probe Q1 under bypassPermissions, the mode Run free launches: the
  # AskUserQuestion call still reaches can_use_tool, and the recorded
  # allow carries updatedInput.answers keyed by the question's words.
  @tag spec: "ontic.harness.claude.req.ask_user_question"
  test "probe Q1: AskUserQuestion waits for the owner on Run free, and their answer allows it with answers keyed by its words" do
    # Replayed up to its can_use_tool: the turn's end would withdraw it.
    asked =
      Enum.find_index(
        records(@q1),
        &match?(%{"msg" => %{"request" => %{"subtype" => "can_use_tool"}}}, &1)
      )

    {events, state} =
      replay_records(Enum.take(records(@q1), asked + 1), state(%{permission: :run_free}))

    assert [
             {:approval_requested,
              %{
                request_id: request,
                tool: "AskUserQuestion",
                kind: :question,
                input_summary: "Which color should the button be?",
                questions: [%{"id" => text, "header" => "Color", "multiple" => false} = q]
              }}
           ] = for({:approval_requested, _} = e <- events, do: e)

    assert Enum.map(q["options"], & &1["label"]) == ["Red", "Blue"]

    {:write, line, _state} =
      Claude.command({:approval, request, {:answers, %{text => ["Red"]}}, nil}, state)

    recorded =
      Enum.find_value(records(@q1), fn
        %{"dir" => "out", "msg" => %{"type" => "control_response", "response" => r}} -> r
        _record -> nil
      end)

    sent = Jason.decode!(IO.iodata_to_binary(line))["response"]
    assert sent["response"]["updatedInput"]["answers"] == %{text => "Red"}
    assert sent["response"] == recorded["response"]
  end

  describe "reliability regressions" do
    test "cancel denies pending non-subagent requests while keeping subagent requests open" do
      state = state(%{permission: :ask})

      req = fn id, tool, input, agent_id ->
        Jason.encode!(%{
          "type" => "control_request",
          "request_id" => id,
          "request" => %{
            "subtype" => "can_use_tool",
            "tool_name" => tool,
            "tool_use_id" => "use-" <> id,
            "input" => input,
            "agent_id" => agent_id
          }
        })
      end

      q_input = %{
        "questions" => [
          %{"question" => "Ship now?", "header" => "Ship", "options" => [%{"label" => "Yes"}]}
        ]
      }

      {events, [], state} =
        feed(
          [
            req.("req-1", "Bash", %{"command" => "ls"}, nil),
            req.("req-2", "AskUserQuestion", q_input, nil),
            req.("req-child", "Bash", %{"command" => "pwd"}, "sa-1")
          ],
          state
        )

      assert length(events) == 3

      {:write, data, cancelled} = Claude.command(:cancel, state)

      written =
        data
        |> IO.iodata_to_binary()
        |> String.split("\n", trim: true)
        |> Enum.map(&Jason.decode!/1)

      denies =
        for %{"type" => "control_response", "response" => r} <- written,
            do: {r["request_id"], get_in(r, ["response", "behavior"])}

      assert Enum.sort(denies) == [{"req-1", "deny"}, {"req-2", "deny"}]

      assert Enum.any?(written, fn
               %{"type" => "control_request", "request" => %{"subtype" => "interrupt"}} -> true
               _ -> false
             end)

      assert {:error, :not_pending} = Claude.command({:approval, "req-1", :allow, nil}, cancelled)
      assert {:error, :not_pending} = Claude.command({:approval, "req-2", :allow, nil}, cancelled)
      assert {:write, _, _} = Claude.command({:approval, "req-child", :allow, nil}, cancelled)

      # error_max_turns, turn errors, and context exhaustion never report :end_turn.
      max_turns =
        Jason.encode!(%{
          "type" => "result",
          "subtype" => "error_max_turns",
          "is_error" => true,
          "terminal_reason" => "max_turns"
        })

      {{events, [], _state}, log} =
        ExUnit.CaptureLog.with_log(fn -> Claude.handle_line(max_turns, state()) end)

      assert {:turn_done, %{stop: :max_turn_requests}} = List.last(events)
      assert log =~ "max turns"

      api_error =
        Jason.encode!(%{
          "type" => "result",
          "subtype" => "error_during_execution",
          "is_error" => true,
          "terminal_reason" => "api_error",
          "result" => "Internal server error (500)"
        })

      {{events, [], _state}, log} =
        ExUnit.CaptureLog.with_log(fn -> Claude.handle_line(api_error, state()) end)

      assert [{:usage, _}, {:notice, %{text: _}}, {:turn_done, %{stop: :turn_error}}] = events
      assert log =~ "claude turn error"

      context_error =
        Jason.encode!(%{
          "type" => "result",
          "subtype" => "error_during_execution",
          "is_error" => true,
          "terminal_reason" => "prompt_too_long",
          "result" => "prompt is too long: 210000 tokens > 200000 maximum"
        })

      {{events, [], _state}, log} =
        ExUnit.CaptureLog.with_log(fn -> Claude.handle_line(context_error, state()) end)

      assert [{:usage, _}, {:notice, %{text: _}}, {:turn_done, %{stop: :context_exhausted}}] =
               events

      assert log =~ "context_exhausted"
    end

    test "autonomous background-subagent turn cannot steal prompted status from a newly written prompt" do
      init = fn ->
        Jason.encode!(%{
          "type" => "system",
          "subtype" => "init",
          "session_id" => "c-race",
          "mcp_servers" => [%{"name" => "ontic", "status" => "connected"}]
        })
      end

      replay_user =
        Jason.encode!(%{
          "type" => "user",
          "isReplay" => true,
          "message" => %{"role" => "user", "content" => "user prompt"}
        })

      ok_result = fn extra ->
        Jason.encode!(
          Map.merge(%{"type" => "result", "subtype" => "success", "is_error" => false}, extra)
        )
      end

      task_started =
        Jason.encode!(%{
          "type" => "system",
          "subtype" => "task_started",
          "task_id" => "sa-1",
          "task_type" => "local_agent",
          "is_backgrounded" => true
        })

      task_done =
        Jason.encode!(%{
          "type" => "system",
          "subtype" => "task_notification",
          "task_id" => "sa-1",
          "status" => "completed"
        })

      # Turn 1 establishes claude_id and starts background subagent sa-1.
      {:write, _, st} =
        Claude.command({:prompt, %{message_id: "m-1", text: "start", context: nil}}, state())

      {_events, [], st} =
        feed([init.(), replay_user, task_started, ok_result.(%{})], st)

      assert st.prompted == 0

      # Race order A: task_notification arrives, then user prompt is written,
      # then Claude runs the autonomous wake turn (with origin: task-notification)
      # before running the user prompt.
      {[{:work_done, _}], [], st_a} = Claude.handle_line(task_done, st)

      {:write, _, st_a} =
        Claude.command({:prompt, %{message_id: "m-2", text: "follow-up", context: nil}}, st_a)

      {auto_events, [], st_a} =
        feed([init.(), ok_result.(%{"origin" => %{"kind" => "task-notification"}})], st_a)

      refute Enum.any?(auto_events, &match?({:turn_done, _}, &1))
      assert st_a.prompted == 1

      {user_events, [], st_a} = feed([init.(), replay_user, ok_result.(%{})], st_a)
      refute Enum.any?(user_events, &match?({:turn_started, %{by: :agent}}, &1))
      assert {:turn_done, %{stop: :end_turn}} = List.last(user_events)
      assert st_a.prompted == 0

      # Race order B: user prompt is written first, then task_notification arrives,
      # then autonomous turn finishes without origin (caught by wake_pending? and not replayed?).
      {[_], [], st_b} = Claude.handle_line(task_started, st)

      {:write, _, st_b} =
        Claude.command({:prompt, %{message_id: "m-3", text: "follow-up 2", context: nil}}, st_b)

      {[{:work_done, _}], [], st_b} = Claude.handle_line(task_done, st_b)
      {auto_events, [], st_b} = feed([init.(), ok_result.(%{})], st_b)

      refute Enum.any?(auto_events, &match?({:turn_done, _}, &1))
      assert st_b.prompted == 1

      {user_events, [], st_b} = feed([init.(), replay_user, ok_result.(%{})], st_b)
      refute Enum.any?(user_events, &match?({:turn_started, %{by: :agent}}, &1))
      assert {:turn_done, %{stop: :end_turn}} = List.last(user_events)
      assert st_b.prompted == 0
    end

    @tag spec: "ontic.harness.claude.req.code_mode_inner_calls"
    test "Code Mode searchTools/describeTool and hostHiddenToolUseIds never open stuck tool calls, and tool_search_tool_result closes matching tools" do
      search_line =
        Jason.encode!(%{
          "type" => "assistant",
          "isVirtual" => true,
          "hostHiddenToolUseIds" => ["repl_search_1"],
          "message" => %{
            "id" => "msg-search",
            "model" => "<synthetic>",
            "content" => [
              %{
                "type" => "tool_use",
                "id" => "repl_search_1",
                "name" => "searchTools",
                "input" => %{"query" => "jira"}
              }
            ]
          }
        })

      describe_line =
        Jason.encode!(%{
          "type" => "assistant",
          "message" => %{
            "id" => "msg-describe",
            "content" => [
              %{
                "type" => "tool_use",
                "id" => "repl_describe_2",
                "name" => "describeTool",
                "input" => %{"name" => "mcp__jira__jira_search"}
              }
            ]
          }
        })

      hidden_result_line =
        Jason.encode!(%{
          "type" => "user",
          "message" => %{
            "content" => [
              %{
                "type" => "tool_result",
                "tool_use_id" => "repl_search_1",
                "content" => "ok",
                "is_error" => false
              }
            ]
          }
        })

      real_tool_line =
        Jason.encode!(%{
          "type" => "assistant",
          "message" => %{
            "id" => "msg-real",
            "content" => [
              %{
                "type" => "tool_use",
                "id" => "toolu_real_1",
                "name" => "mcp__jira__jira_search",
                "input" => %{"jql" => "project = CRM"}
              }
            ]
          }
        })

      mcp_result_line =
        Jason.encode!(%{
          "type" => "user",
          "message" => %{
            "content" => [
              %{
                "type" => "mcp_tool_result",
                "tool_use_id" => "toolu_real_1",
                "content" => "CRM-123",
                "is_error" => false
              }
            ]
          }
        })

      {events, [], st} =
        feed(
          [search_line, describe_line, hidden_result_line, real_tool_line, mcp_result_line],
          state()
        )

      started = for {:tool_started, info} <- events, do: info
      updated = for {:tool_updated, info} <- events, do: info

      assert [%{call_id: "toolu_real_1", name: "mcp__jira__jira_search"}] = started
      assert [%{call_id: "toolu_real_1", status: :completed, summary: "CRM-123"}] = updated
      assert MapSet.member?(st.hidden_tools, "repl_search_1")
      assert MapSet.member?(st.hidden_tools, "repl_describe_2")
    end
  end
end
