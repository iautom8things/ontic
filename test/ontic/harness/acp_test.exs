defmodule Ontic.Harness.ACPTest do
  # The ACP v1 client core, line by line, on a minimal harness module
  # (TestAgent) and agy's S0a recordings in test/fixtures/acp. No process
  # starts here; test/ontic/harness/antigravity_test.exs drives whole
  # sessions against the fake agy.
  use ExUnit.Case, async: true

  @moduletag :harness

  alias Ontic.Harness.{ACP, Antigravity, Command, Grok}
  alias Ontic.Harness.ACP.Protobuf
  alias Ontic.Runtime.Gate
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Runtime.Launch

  @all_fixtures Path.expand("../../fixtures", __DIR__)
  @fixtures Path.expand("../../fixtures/acp", __DIR__)

  defmodule TestAgent do
    @moduledoc false
    # The least an ACP harness module gives the core: no instructions in
    # the session's params, tools by their ACP name, and two config options
    # when the test asks for them.
    @behaviour Ontic.Harness.ACP

    @impl Ontic.Harness.ACP
    def open_params(_kind, state), do: %{"cwd" => state.cwd, "mcpServers" => []}

    @impl Ontic.Harness.ACP
    def tool(call, _state) do
      name = call["name"] || ""
      input = call["rawInput"] || %{}
      server = if String.starts_with?(name, "mcp_ontic_"), do: "ontic"

      %{
        call_id: call["toolCallId"],
        name: name,
        kind: :tool,
        summary: call["title"] || name,
        server: server,
        gate: %{tool: "Bash", input: %{"command" => input["CommandLine"] || ""}}
      }
    end

    @impl Ontic.Harness.ACP
    def store(_id, _state), do: nil

    @impl Ontic.Harness.ACP
    def configure(_result, %{extra: %{config: config}}), do: config
    def configure(_result, _state), do: []
  end

  defmodule StubGate do
    @moduledoc false
    # Stands in for Ontic.Runtime.Gate: reports each call to the test and
    # answers what the call's command asks for.
    def answer(call, _context) do
      send(self(), {:gate_answer, call})

      if call.input["command"] =~ "rm ",
        do: {:deny, "Held for Owner as hold h-31."},
        else: :allow
    end

    # A command naming UNHELD stands for an ask hold the gate could not open.
    def ask(call, _context) do
      send(self(), {:gate_ask, call})

      if call.input["command"] =~ "UNHELD",
        do: {:deny, "Ontic could not open a hold for this call."},
        else: {:ask, nil}
    end
  end

  ## Helpers

  defp records(name) do
    @fixtures
    |> Path.join(name)
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  defp recorded_init,
    do: @fixtures |> Path.join("agy_initialize_reply.json") |> File.read!() |> Jason.decode!()

  # agy's recorded initialize result, with sessionCapabilities replaced.
  defp init_result(session_caps \\ nil, opts \\ []) do
    result = recorded_init()["msg"]["result"]

    result =
      if session_caps,
        do:
          result
          |> put_in(["agentCapabilities", "sessionCapabilities"], session_caps)
          |> put_in(["agentCapabilities", "loadSession"], Map.has_key?(session_caps, "load")),
        else: result

    Map.merge(result, Map.new(opts))
  end

  defp launch(attrs) do
    struct!(
      %Launch{
        session_id: "0193f1c2-7a4e-7b10-9c3d-5e6f7a8b9c0d",
        harness: :antigravity,
        executable: "/shims/agy",
        argv: ["acp"],
        env: [{"ONTIC_MCP_TOKEN", Enum.join(["ontic", "test", "tok", "A1"], "_")}],
        cwd: "/tmp/ontic-work",
        profile: "personal",
        permission: :ask,
        instructions: "",
        mcpd_mounts: []
      },
      attrs
    )
  end

  defp start(attrs \\ [], opts \\ []) do
    ACP.start(TestAgent, launch(attrs), Keyword.merge([gate: StubGate], opts))
  end

  defp decode(lines), do: Enum.map(lines, &Jason.decode!(IO.iodata_to_binary(&1)))

  # Feeds messages through handle_line/2: {events, decoded replies, state}.
  defp feed(msgs, state) do
    Enum.reduce(List.wrap(msgs), {[], [], state}, fn msg, {events, replies, state} ->
      line = if is_binary(msg), do: msg, else: Jason.encode!(msg)
      {e, r, state} = ACP.handle_line(line, state)
      {events ++ e, replies ++ decode(r), state}
    end)
  end

  defp result(id, result), do: %{"jsonrpc" => "2.0", "id" => id, "result" => result}

  defp error(id, code, message),
    do: %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => code, "message" => message}}

  defp update(update),
    do: %{
      "jsonrpc" => "2.0",
      "method" => "session/update",
      "params" => %{"sessionId" => "s-1", "update" => update}
    }

  defp chunk(text),
    do:
      update(%{
        "sessionUpdate" => "agent_message_chunk",
        "content" => %{"type" => "text", "text" => text}
      })

  @four_options [
    %{"optionId" => "allow", "kind" => "allow_once"},
    %{"optionId" => "allow-always", "kind" => "allow_always"},
    %{"optionId" => "deny", "kind" => "reject_once"},
    %{"optionId" => "deny-always", "kind" => "reject_always"}
  ]

  defp permission(id, command, options \\ @four_options) do
    %{
      "jsonrpc" => "2.0",
      "id" => id,
      "method" => "session/request_permission",
      "params" => %{
        "sessionId" => "s-1",
        "toolCall" => %{
          "toolCallId" => "call-" <> to_string(id),
          "name" => "run_command",
          "kind" => "execute",
          "title" => command,
          "rawInput" => %{"CommandLine" => command}
        },
        "options" => options
      }
    }
  end

  # A session opened with session/new and ready for a prompt.
  defp open(attrs \\ [], opts \\ [], init \\ nil) do
    {[_init], state} = start(attrs, opts)
    {[], [new], state} = feed(result(1, init || init_result()), state)
    assert new["method"] == "session/new"
    {_events, [], state} = feed(result(new["id"], %{"sessionId" => "s-1"}), state)
    state
  end

  defp prompt!(state, text \\ "Who owns the export bug?") do
    {:write, line, state} =
      ACP.command({:prompt, %{message_id: "m-1", text: text, context: nil}}, state)

    {hd(decode([line])), state}
  end

  defp selected(reply), do: get_in(reply, ["result", "outcome", "optionId"])

  ## Subagents

  defp tool_call(id, name, input, extra \\ %{}) do
    update(
      Map.merge(
        %{
          "sessionUpdate" => "tool_call",
          "toolCallId" => id,
          "name" => name,
          "title" => "Subagent call",
          "status" => "in_progress",
          "rawInput" => input
        },
        extra
      )
    )
  end

  defp tool_update(id, extra),
    do: update(Map.merge(%{"sessionUpdate" => "tool_call_update", "toolCallId" => id}, extra))

  defp done_with(id, status, text) do
    tool_update(id, %{
      "status" => status,
      "content" => [%{"type" => "content", "content" => %{"type" => "text", "text" => text}}]
    })
  end

  defp work(events),
    do: for({kind, _} = e <- events, kind in [:work_started, :work_updated, :work_done], do: e)

  @tag spec: "ontic.harness.acp.req.subagent_projection"
  test "invoke_subagent starts a subagent beside its call, its _meta progress updates it, and its result finishes it with the result's words" do
    {_prompt, state} = open() |> prompt!()

    {events, [], state} =
      feed(
        tool_call("call-s1", "invoke_subagent", %{
          "role" => "Read the sources",
          "type_name" => "researcher"
        }),
        state
      )

    assert Enum.map(events, &elem(&1, 0)) == [:tool_started, :work_started]

    assert work(events) == [
             {:work_started,
              %{
                work_id: "call-s1",
                call_id: "call-s1",
                name: "Read the sources",
                agent_type: "researcher",
                background?: false
              }}
           ]

    {events, [], state} =
      feed(
        tool_update("call-s1", %{
          "status" => "in_progress",
          "_meta" => %{"subagent" => %{"toolUses" => 3, "tokens" => 1_200, "lastTool" => "Read"}}
        }),
        state
      )

    assert events == [
             {:work_updated,
              %{work_id: "call-s1", tool_uses: 3, tokens: 1_200, last_action: "Read"}}
           ]

    {events, [], state} =
      feed(done_with("call-s1", "completed", ~s({"result": "Three sources read."})), state)

    assert [{:tool_updated, %{status: :completed}}, {:work_done, done}] = events
    assert done == %{work_id: "call-s1", status: :completed, summary: "Three sources read."}
    assert state.work == %{}
  end

  ## initialize

  @tag spec: "ontic.harness.acp.req.client_info"
  @tag spec: "ontic.harness.acp.scn.wrong_protocol_version"
  test "a reply with protocol version 2 writes no session method and ends the session as error" do
    {_, state} = start(resume_id: "s-7f3a")
    {events, replies, state} = feed(result(1, init_result(nil, protocolVersion: 2)), state)

    assert replies == []
    assert [{:turn_failed, %{reason: :error, detail: detail}}] = events
    assert detail =~ "protocol version 2"

    assert {:error, :not_open} =
             ACP.command({:prompt, %{message_id: "m", text: "x", context: nil}}, state)
  end

  ## Resume or load

  @tag spec: "ontic.harness.acp.req.resume_or_load"
  @tag spec: "ontic.harness.acp.scn.load_replay_discarded"
  test "a load-only fixture loads s-7f3a, and the updates agy replays before answering produce nothing" do
    {_, state} = start(resume_id: "s-7f3a")
    {[], [load], state} = feed(result(1, init_result(%{"load" => %{}})), state)
    assert load["method"] == "session/load"
    assert load["params"]["sessionId"] == "s-7f3a"

    # The recorded load: every update agy wrote before its answer.
    replayed =
      for %{"dir" => "in", "msg" => %{"method" => "session/update"} = msg} <-
            records("agy_session_load_replay.jsonl"),
          do: msg

    assert length(replayed) >= 4
    assert {[], [], state} = feed(replayed, state)

    {events, [], state} = feed(result(load["id"], %{"sessionId" => "s-7f3a"}), state)
    assert [{:session_started, %{harness_session_id: "s-7f3a"}}, {:mcp_status, _}] = events

    # The next thing out is the new message's prompt, which starts the turn.
    {prompt, _state} = prompt!(state, "What changed since Tuesday?")
    assert prompt["method"] == "session/prompt"
    assert [%{"text" => "What changed since Tuesday?"}] = prompt["params"]["prompt"]
  end

  ## Ids

  @tag spec: "ontic.harness.acp.req.id_correlation"
  @tag spec: "ontic.harness.acp.scn.responses_out_of_order"
  test "responses out of order resolve their own requests, a stray id resolves nothing, and perm-1 gets one reply" do
    config = [{"model", "gemini-4-neon"}, {"thought_level", "low"}]
    {_, state} = start([], extra: %{config: config})
    {[], [new], state} = feed(result(1, init_result()), state)
    {_events, [first, second], state} = feed(result(new["id"], %{"sessionId" => "s-1"}), state)

    assert [first["id"], second["id"]] == [3, 4]
    assert Map.keys(state.pending) == [3, 4]
    assert Enum.uniq([1, new["id"], first["id"], second["id"]]) == [1, 2, 3, 4]

    {[], [], state} = feed(result(4, %{}), state)
    assert Map.keys(state.pending) == [3]
    {[], [], state} = feed(result(3, %{}), state)
    assert state.pending == %{}
    {[], [], state} = feed(result(99, %{}), state)
    assert state.pending == %{}

    {events, [], state} = feed(permission("perm-1", "mix test"), state)
    assert [{:approval_requested, %{request_id: "perm-1"}}] = events

    {:write, line, state} = ACP.command({:approval, "perm-1", :deny, nil}, state)
    assert [%{"id" => "perm-1"} = reply] = decode([line])
    assert selected(reply) == "deny"
    assert {:error, :not_pending} = ACP.command({:approval, "perm-1", :deny, nil}, state)
  end

  ## Updates

  @tag spec: "ontic.harness.acp.req.updates_lossless"
  @tag spec: "ontic.harness.acp.scn.five_thousand_chunks"
  @tag spec: "ontic.harness.acp.scn.unknown_variant_ignored"
  test "5,000 chunks with an unknown update variant give 5,000 text deltas in order, then one turn_done" do
    {prompt, state} = open() |> prompt!()
    hologram = update(%{"sessionUpdate" => "hologram_frame", "frame" => 7})
    [first | rest] = for n <- 1..5000, do: chunk(Integer.to_string(n))

    {events, [], _state} =
      feed(
        [first, hologram | rest] ++ [result(prompt["id"], %{"stopReason" => "end_turn"})],
        state
      )

    texts = for {:text_delta, %{text: text}} <- events, do: text
    assert texts == Enum.map(1..5000, &Integer.to_string/1)
    assert [{:turn_done, %{stop: :end_turn}}] = for({:turn_done, _} = e <- events, do: e)
    assert {:turn_done, %{stop: :end_turn}} = List.last(events)
  end

  @tag spec: "ontic.harness.acp.req.one_prompt"
  @tag spec: "ontic.harness.acp.scn.second_prompt_refused"
  test "a prompt while one is outstanding writes nothing and answers turn_running" do
    {first, state} = open() |> prompt!()

    assert {:error, :turn_running} =
             ACP.command(
               {:prompt, %{message_id: "m-2", text: "Also check the Jira filter", context: nil}},
               state
             )

    {_events, [], state} = feed(result(first["id"], %{"stopReason" => "end_turn"}), state)
    {second, _state} = prompt!(state, "Also check the Jira filter")
    assert second["method"] == "session/prompt"
    assert second["id"] > first["id"]
  end

  @tag spec: "ontic.ontology.req.turn_truth"
  test "a prompt that arrives before the session opens goes once the session is open" do
    brief = "<ontic-context>\nBackup cadence: Weekly [[f-backup]]\n</ontic-context>"
    {_, state} = start()

    {:write, [], state} =
      ACP.command(
        {:prompt, %{message_id: "m-1", text: "Hello", context: brief}},
        state
      )

    {[], [new], state} = feed(result(1, init_result()), state)

    {[{:session_started, _}, {:mcp_status, _}], [prompt], _state} =
      feed(result(new["id"], %{"sessionId" => "s-1"}), state)

    assert prompt["method"] == "session/prompt"
    assert [%{"text" => text}] = prompt["params"]["prompt"]
    assert text == brief <> "\n\nHello"
  end

  ## Permission requests

  @tag spec: "ontic.harness.acp.req.once_only_irreversible"
  @tag spec: "ontic.harness.acp.scn.irreversible_once_only"
  @tag spec: "ontic.runtime.floor.ask_once_only"
  @tag spec: "ontic.runtime.floor.scenario.codex_and_acp_never_always"
  test "an rm the gate holds, approved and then denied, gets allow_once then reject_once and never an always" do
    rm = "rm -rf /Users/example/Documents/old-exports"
    state = open()

    {[{:approval_requested, %{request_id: 7}}], [], state} = feed(permission(7, rm), state)
    {:write, approve, state} = ACP.command({:approval, 7, :allow, nil}, state)

    {[{:approval_requested, %{request_id: 8}}], [], state} = feed(permission(8, rm), state)
    {:write, deny, _state} = ACP.command({:approval, 8, :deny, "Not those exports."}, state)

    assert [selected(hd(decode([approve]))), selected(hd(decode([deny])))] == ["allow", "deny"]

    # Run free, the gate answers at once, and a held call is rejected once.
    free = open(permission: :run_free)
    {[], [held], _free} = feed(permission(9, rm), free)
    assert selected(held) == "deny"
    assert_received {:gate_answer, %{tool_use_id: "call-9"}}
  end

  @tag spec: "ontic.harness.acp.req.agy_floor"
  @tag spec: "ontic.runtime.floor.one_time_allowance"
  test "a hook's recorded check answers the first request for its call: allow allows, hold rejects, and a repeated or reused id is checked again" do
    session = Ecto.UUID.generate()
    :ok = Rows.open(session, Gate.context(cwd: "/tmp/ontic-work"))
    on_exit(fn -> Rows.close(session) end)
    free = open(session_id: session, permission: :run_free)
    rm = "rm -rf /Users/example/Documents/old-exports"

    reuse = fn request, call_id ->
      put_in(request, ["params", "toolCall", "toolCallId"], call_id)
    end

    # The hook's check spent an approved allowance on call-1.
    :ok = Rows.checked!(session, "call-1", :allow)
    {[], [approved], free} = feed(permission(1, rm), free)
    assert selected(approved) == "allow"

    # The hook timed out after the gate opened a hold on call-2.
    :ok = Rows.checked!(session, "call-2", :hold)
    {[], [held], free} = feed(permission(2, rm), free)
    assert selected(held) == "deny"
    refute_received {:gate_answer, _}

    # A second request for call-1 is checked again, and so is an rm that
    # reuses the id of a mix test the gate allowed.
    {[], [again], free} = feed(reuse.(permission(3, rm), "call-1"), free)
    assert selected(again) == "deny"
    assert_received {:gate_answer, %{tool_use_id: "call-1"}}

    {[], [ran], free} = feed(permission(4, "mix test"), free)
    assert selected(ran) == "allow"
    :ok = Rows.checked!(session, "call-4", :allow)
    {[], [reused], _free} = feed(reuse.(permission(5, rm), "call-4"), free)
    assert selected(reused) == "deny"
    assert_received {:gate_answer, %{tool_use_id: "call-4", input: %{"command" => ^rm}}}
  end

  ## Stop and close

  @tag spec: "ontic.harness.acp.req.cancel_and_close"
  @tag spec: "ontic.harness.acp.scn.stop_cancels_pending"
  test "Stop cancels the session, answers both waiting requests cancelled, and the turn ends cancelled" do
    {prompt, state} = open() |> prompt!()
    {_events, [], state} = feed([permission(12, "mix test"), permission(13, "mix format")], state)

    {:write, lines, state} = ACP.command(:cancel, state)
    [cancel | replies] = decode(lines)

    assert cancel["method"] == "session/cancel"
    assert cancel["params"]["sessionId"] == "s-1"
    refute Map.has_key?(cancel, "id")
    assert Enum.sort(Enum.map(replies, & &1["id"])) == [12, 13]
    assert Enum.all?(replies, &(get_in(&1, ["result", "outcome", "outcome"]) == "cancelled"))

    {events, [], _state} = feed(result(prompt["id"], %{"stopReason" => "cancelled"}), state)
    assert {:turn_done, %{stop: :cancelled}} = List.last(events)
  end

  @tag spec: "ontic.harness.acp.req.cancel_and_close"
  @tag spec: "ontic.harness.acp.scn.close_when_advertised"
  test "close writes session/close when initialize advertised close, and nothing when it did not" do
    {:write, line, _state} = ACP.command(:close, open())
    assert [%{"method" => "session/close", "params" => %{"sessionId" => "s-1"}}] = decode([line])

    no_close = init_result(%{"resume" => %{}, "load" => %{}})
    assert {:error, :no_close} = ACP.command(:close, open([], [], no_close))
  end

  ## Failures and usage

  @tag spec: "ontic.harness.acp.req.failures_and_usage"
  @tag spec: "ontic.harness.acp.scn.login_expired"
  test "-32000 on session/new or session/prompt ends the turn as login_expired" do
    {prompt, state} = open() |> prompt!()
    {events, [], _state} = feed(error(prompt["id"], -32000, "Authentication required"), state)
    assert [{:turn_failed, %{reason: :login_expired}}] = events

    # agy's recorded answer to session/new on an empty home.
    [new_error] =
      for %{"dir" => "in", "msg" => %{"id" => 2, "error" => _} = msg} <-
            records("agy_login_error.jsonl"),
          do: msg

    {_, state} = start()
    {[], [_new], state} = feed(result(1, init_result()), state)
    assert {[{:turn_failed, %{reason: :login_expired}}], [], _} = feed(new_error, state)
  end

  @tag spec: "ontic.harness.acp.req.history_from_store"
  test "the protobuf reader splits a recorded agy step into fields, and malformed bytes give :error" do
    [first | _] = records("agy_store_steps.jsonl")
    {:ok, fields} = Protobuf.decode(Base.decode16!(first["step_payload"], case: :mixed))

    assert Protobuf.integer(fields, 1) == 14
    assert fields |> Protobuf.message(19) |> Protobuf.string(2) =~ "ALPHA-7"
    assert Protobuf.path(fields, [5, 1]) |> Protobuf.integer(1) > 0

    for bad <- [<<0x0A, 0x05, 1>>, <<0x0B>>, <<0x80>>, <<0x00, 0x01>>],
        do: assert(Protobuf.decode(bad) == :error)

    assert Protobuf.message([{1, 2, <<0xFF>>}], 1) == nil
    assert Protobuf.string([{1, 2, <<0xFF>>}], 1) == nil
  end

  @tag spec: "ontic.runtime.session.req.image_messages"
  test "ACP sends a base64 image block after the text" do
    png =
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aCioAAAAASUVORK5CYII="

    path = Path.join(Ontic.TestTmp.dir!("acp-image"), "image.png")
    File.write!(path, Base.decode64!(png))

    input = %{
      message_id: "attach",
      text: "Inspect this",
      context: nil,
      attachments: [%{path: path, mime: "image/png"}]
    }

    {:write, wire, _state} = ACP.command({:prompt, input}, open())
    request = wire |> IO.iodata_to_binary() |> Jason.decode!()

    assert request["params"]["prompt"] == [
             %{"type" => "text", "text" => "Inspect this"},
             %{"type" => "image", "data" => png, "mimeType" => "image/png"}
           ]
  end

  @tag spec: "ontic.harness.acp.req.updates_lossless"
  test "Antigravity and Grok keep thought chunks separate from the reply" do
    for adapter <- [Antigravity, Grok] do
      {_, state} = open() |> prompt!()

      messages =
        for text <- ["One", " two"] do
          update(%{
            "sessionUpdate" => "agent_thought_chunk",
            "content" => %{"type" => "text", "text" => text}
          })
        end

      {events, _} =
        Enum.flat_map_reduce(messages ++ [chunk("Answer")], state, fn msg, state ->
          msg = put_in(msg, ["params", "_meta"], %{"promptId" => "p", "streamStartMs" => 7})
          {events, [], state} = adapter.handle_line(Jason.encode!(msg), state)
          {events, state}
        end)

      assert [
               {:thinking, %{on: true, message_id: id}},
               {:thinking_delta, %{message_id: id, text: "One"}},
               {:thinking_delta, %{message_id: id, text: " two"}},
               {:thinking, %{on: false, message_id: id}},
               {:text_delta, %{message_id: id, text: "Answer"}}
             ] = events

      if adapter == Grok, do: assert(id == "p:7")
    end
  end

  @tag spec: "ontic.harness.acp.req.commands_and_status"
  @tag spec: "ontic.runtime.session.req.command_turns"
  test "Antigravity and Grok report MCP server statuses, command catalogs, and defer instructions past slash commands" do
    feed_mod = fn mod, lines, state ->
      Enum.reduce(lines, {[], state}, fn line, {events, state} ->
        {e, _w, state} = mod.handle_line(Jason.encode!(line), state)
        {events ++ e, state}
      end)
    end

    read_jsonl = fn rel ->
      @all_fixtures
      |> Path.join(rel)
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)
    end

    statuses = fn events -> for {:mcp_status, %{servers: servers}} <- events, do: servers end

    # Antigravity: configured ontic+mount and available_commands_update catalog.
    {_init, agy_state} =
      Antigravity.handshake(
        launch(harness: :antigravity, permission: :run_free, mcpd_mounts: ["slack"], model: nil)
      )

    agy_rec = read_jsonl.("antigravity/probe_ow_skills_base.jsonl")
    [opened] = for %{"dir" => "in", "msg" => %{"id" => 2} = msg} <- agy_rec, do: msg

    {events, agy_state} =
      feed_mod.(Antigravity, [%{recorded_init()["msg"] | "id" => 1}, opened], agy_state)

    assert [
             [
               %{name: "ontic", status: :configured, foreign?: false},
               %{name: "slack", status: :configured, foreign?: false}
             ]
           ] = statuses.(events)

    [cmd_update] =
      for %{
            "dir" => "in",
            "msg" =>
              %{"params" => %{"update" => %{"sessionUpdate" => "available_commands_update"}}} =
                msg
          } <- agy_rec,
          uniq: true,
          do: msg

    {[{:commands, %{entries: agy_cmds}}], _} = feed_mod.(Antigravity, [cmd_update], agy_state)
    assert length(agy_cmds) == 58
    assert %{"name" => "compact"} = Enum.find(agy_cmds, &(&1["name"] == "compact"))

    # Grok: server statuses + commands catalog + slash command defers instructions.
    {_init, grok_state} =
      Grok.handshake(
        launch(
          harness: :grok,
          executable: "/shims/grok",
          profile_home: "/tmp/ontic-test/home/.grok-personal",
          permission: :run_free,
          instructions: "Answer briefly.",
          mcpd_mounts: ["slack"]
        )
      )

    grok_rec = read_jsonl.("grok/probe_s3_commands_status.jsonl")

    replies =
      for %{"dir" => "in", "msg" => %{"id" => id} = msg} <- grok_rec, id in [1, 2], do: msg

    {events, grok_state} = feed_mod.(Grok, replies, grok_state)

    assert [[%{name: "ontic", status: :configured}, %{name: "slack", status: :configured}]] =
             statuses.(events)

    later = for %{"dir" => "in", "msg" => %{"method" => _} = msg} <- grok_rec, do: msg
    {events, grok_state} = feed_mod.(Grok, later, grok_state)
    last = events |> statuses.() |> List.last() |> Map.new(&{&1.name, &1})

    assert %{status: :failed, error: "MCP server 'broken' handshake failed" <> _, foreign?: true} =
             last["broken"]

    assert %{status: :connected, error: nil} = last["probe"]
    assert [{:commands, %{entries: grok_cmds}} | _] = for({:commands, _} = e <- events, do: e)
    assert length(grok_cmds) == 79
    assert {:error, :unsupported} = Grok.command(:mcp_status, grok_state)

    {:write, line, grok_state} =
      Grok.command({:prompt, %{message_id: "m-1", text: "/context", context: nil}}, grok_state)

    %{"id" => id, "params" => %{"prompt" => [%{"type" => "text", "text" => "/context"}]}} =
      Jason.decode!(IO.iodata_to_binary(line))

    {_, grok_state} =
      feed_mod.(Grok, [result(id, %{"stopReason" => "end_turn"})], grok_state)

    next = %{
      message_id: "m-2",
      text: "What's open?",
      context: "<ontic-context>\nBrief\n</ontic-context>"
    }

    {:write, line, _} = Grok.command({:prompt, next}, grok_state)
    [%{"text" => text}] = Jason.decode!(IO.iodata_to_binary(line))["params"]["prompt"]
    assert text == Command.text(%{next | context: "Answer briefly.\n\n" <> next.context})
  end

  describe "reliability regressions" do
    test "prompt errors emit :turn_error or :context_exhausted, handshake_wait_ms is exported, and classify_exit detects quota" do
      {prompt, state} = open() |> prompt!()

      {{events, [], _}, log} =
        ExUnit.CaptureLog.with_log(fn ->
          feed(error(prompt["id"], -32_603, "Model unavailable"), state)
        end)

      assert [{:notice, %{text: text}}, {:turn_done, %{stop: :turn_error}}] = events
      assert text =~ "Model unavailable"
      assert log =~ "acp turn error"

      {prompt, state} = open() |> prompt!()

      {{events, [], _}, log} =
        ExUnit.CaptureLog.with_log(fn ->
          feed(error(prompt["id"], -32_603, "maximum context length exceeded"), state)
        end)

      assert [{:notice, _}, {:turn_done, %{stop: :context_exhausted}}] = events
      assert log =~ "context_exhausted"

      for {data, stop} <- [
            {%{"kind" => "contextWindowExceeded"}, :context_exhausted},
            {%{"kind" => "other"}, :turn_error}
          ] do
        {prompt, state} = open() |> prompt!()
        wordless = %{"code" => -32_603, "data" => data}

        {{events, [], _}, log} =
          ExUnit.CaptureLog.with_log(fn ->
            feed(%{"jsonrpc" => "2.0", "id" => prompt["id"], "error" => wordless}, state)
          end)

        assert [{:notice, %{text: text}}, {:turn_done, %{stop: ^stop}}] = events
        assert text =~ "it gave no reason in words"
        assert log =~ "sent an error without a message: code -32603, keys code, data"
      end

      for mod <- [Antigravity, Grok] do
        data = %{"status" => "RESOURCE_EXHAUSTED", "reset" => "2026-12-30T03:00:00Z"}

        assert {:quota, ~U[2026-12-30 03:00:00Z], _detail} =
                 mod.failure(%{"code" => 429, "data" => data}, open())
      end

      assert ACP.handshake_wait_ms() == 30_000
      assert Antigravity.handshake_wait_ms() == 30_000
      assert Grok.handshake_wait_ms() == 30_000

      state = open()

      for mod <- [ACP, Antigravity, Grok] do
        assert mod.classify_exit(1, "RESOURCE_EXHAUSTED: quota exceeded", state) == :quota
        assert mod.classify_exit(1, "rate limit exceeded", state) == :quota
        assert mod.classify_exit(1, "out of credits", state) == :quota
        assert mod.classify_exit(1, "Authentication required", state) == :login_expired
        assert mod.classify_exit(1, "crash at line 429", state) == :crashed
      end
    end
  end
end
