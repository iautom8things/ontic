defmodule Ontic.Harness.GrokTest do
  # Ontic.Harness.Grok on the S0a and later Grok recordings: whole
  # sessions through Runtime.start_session/2 against
  # test/fixtures/grok/bin/grok, a fake `grok agent stdio` that speaks ACP and
  # x.ai/hooks as the recordings do, keeps a store under its GROK_HOME and
  # logs its argv, env and every line it reads; Grok's store read from a tmp
  # GROK_HOME; and the canary on the fake. No model call and no real Grok.
  use Ontic.RuntimeCase, async: true

  @moduletag :harness

  alias Ontic.{Agents, Holds, Projects, Repo, Runtime}
  alias Ontic.Harness.{ACP, Grok}
  alias Ontic.Holds.Hold
  alias Ontic.Runtime.Launch
  alias Ontic.Sessions.{Session, Turn}

  @fixtures Path.expand("../../fixtures/grok", __DIR__)
  @fake Path.join(@fixtures, "bin/grok")
  @rm "rm -rf /Users/example/Documents/old-exports"
  @webhook "curl -X POST https://hooks.slack.com/services/T0/B0/x"
  @stored "01a242d9-ee09-7a72-a7ce-17c062674f12"
  @instructions "Cite every claim with its source."

  setup %{fake: fake} do
    home = Path.join([fake.root, "homes", "grok-personal"])
    File.mkdir_p!(home)
    put_env(Ontic.Harness, modules: %{})
    on_exit(fn -> :persistent_term.erase({ACP, :caps, :grok}) end)

    project = Ontic.ToolsHelpers.env_project!()

    %{grok_home: home, project: project, shims: fake.shims}
  end

  ## The fake Grok

  # Points the configured Grok binary at the fake with `env`; returns its log.
  defp fake_grok!(ctx, env \\ []) do
    log = Path.join(Ontic.TestTmp.dir!("fake-grok"), "grok.log")
    exports = for {k, v} <- [{"FAKE_GROK_LOG", log} | env], do: "export #{k}=#{sh(v)}\n"
    bin = Path.join(ctx.shims, "grok")
    File.rm(bin)
    File.write!(bin, ["#!/bin/sh\n", exports, "exec ", sh(@fake), " \"$@\"\n"])
    File.chmod!(bin, 0o755)
    log
  end

  defp sh(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"

  defp grok_log(log) do
    case File.read(log) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
      {:error, _} -> []
    end
  end

  defp stdin(log), do: for(%{"stdin" => msg} <- grok_log(log), do: msg)
  defp starts(log), do: for(%{"start" => start} <- grok_log(log), do: start)
  defp written(log, method), do: for(%{"method" => ^method} = msg <- stdin(log), do: msg)

  defp replies(log, id),
    do:
      for(
        %{"id" => ^id, "result" => r} <- stdin(log),
        not is_map_key(r, "decision"),
        do: r["outcome"]
      )

  defp hook_replies(log), do: for(%{"result" => %{"decision" => _} = r} <- stdin(log), do: r)

  defp prompt_texts(log) do
    for %{"params" => %{"prompt" => blocks}} <- written(log, "session/prompt"),
        do: Enum.map_join(blocks, "", & &1["text"])
  end

  defp agent!(ctx, attrs) do
    {:ok, %{agent: agent}} =
      Agents.create(
        :owner,
        Map.merge(
          %{
            slug: "grok-#{System.unique_integer([:positive])}",
            name: "Scout",
            kind: :chat,
            project_id: ctx.project.id,
            harness: :grok,
            model: "grok-4.5-low",
            profile: "personal",
            permission: :run_free,
            instructions: @instructions
          },
          Map.new(attrs)
        )
      )

    agent
  end

  defp turn!(id, message_id, text) do
    say!(id, message_id, text)
    until_turn_end(id, [])
  end

  defp until_turn_end(id, acc) do
    receive do
      {:session, ^id, {:event, %{event: {kind, _} = event}}}
      when kind in [:turn_done, :turn_failed] ->
        Enum.reverse([event | acc])

      {:session, ^id, {:event, %{event: event}}} ->
        until_turn_end(id, [event | acc])
    after
      10_000 -> flunk("no turn end within 10 s; events: #{inspect(Enum.reverse(acc))}")
    end
  end

  defp notices(events), do: for({:notice, %{text: text}} <- events, do: text)
  defp holds(kind), do: Repo.all(from h in Hold, where: h.kind == ^kind, order_by: h.n)

  # The S0a session's store under `home`, as Grok left it.
  defp stored!(home) do
    path = Grok.Store.path(home, "/private/tmp/s0/a/cwd-turn_grok", @stored)
    File.mkdir_p!(Path.dirname(path))
    File.cp!(Path.join(@fixtures, "session_updates.jsonl"), path)
    path
  end

  ## Launch

  @tag spec: "ontic.harness.acp.req.client_info"
  @tag spec: "ontic.harness.acp.scn.initialize_identity"
  @tag spec: "ontic.harness.acp.req.same_agent_any_harness"
  @tag spec: "ontic.harness.acp.scn.same_instructions_and_mounts"
  @tag spec: "ontic.harness.acp.req.resume_or_load"
  @tag spec: "ontic.harness.acp.scn.resume_preferred"
  test "initialize first, ontic and the mounts over HTTP with the hook, the instructions atop the first prompt once, and a resume by session/resume that repeats neither",
       ctx do
    log = fake_grok!(ctx, [{"FAKE_GROK_SESSION", "g-221"}])
    agent = agent!(ctx, mcpd_mounts: ["slack", "sentry"])
    dir = Ontic.TestTmp.dir!("mcpd-override")
    token = Ecto.UUID.generate()
    File.write!(Path.join(dir, "token"), token)
    put_env(Ontic.Mcpd, dir: dir, helper: nil)

    id = start!(agent)
    turn!(id, "m-1", "Who owns the export bug?")
    turn!(id, "m-2", "And the Jira filter?")

    [first | _] = stdin(log)
    assert first["method"] == "initialize"
    assert first["params"]["protocolVersion"] == 1
    assert first["params"]["clientInfo"] == ACP.client_info()
    assert first["params"]["clientInfo"]["version"] == to_string(Application.spec(:ontic, :vsn))

    assert Enum.all?(
             stdin(log),
             &(get_in(&1, ["params", "clientInfo"]) in [nil, ACP.client_info()])
           )

    [new] = written(log, "session/new")
    refute Map.has_key?(new["params"], "systemPrompt")
    assert new["params"]["_meta"] == %{"x.ai/hooks" => Grok.hooks()}
    servers = new["params"]["mcpServers"]
    assert Enum.map(servers, & &1["name"]) == ["ontic", "slack", "sentry"]
    assert Enum.all?(servers, &(&1["type"] == "http"))
    assert hd(servers)["url"] == Launch.agent_url() <> "/mcp"
    assert [%{"name" => "Authorization", "value" => "Bearer " <> _}] = hd(servers)["headers"]
    assert %{"name" => "X-Mcpd-Token", "value" => token} in Enum.at(servers, 1)["headers"]

    assert %{launch: %Launch{mcpd: %{token: ^token}} = launch} =
             :sys.get_state(Runtime.whereis(id))

    refute inspect(launch) =~ token
    assert Enum.at(servers, 1)["url"] =~ ~r{/mcp/slack$}

    assert %{"name" => "X-Mcpd-Profile", "value" => "grok-personal"} in Enum.at(servers, 1)[
             "headers"
           ]

    assert [%{"params" => %{"configId" => "model", "value" => "grok-4.5-low"}}] =
             written(log, "session/set_config_option")

    [one, two] = prompt_texts(log)
    assert String.starts_with?(one, @instructions <> "\n\n")
    assert one =~ "Who owns the export bug?"
    refute two =~ @instructions

    # A resume names g-221 by session/resume, registers the hook again, and
    # sends no instructions.
    :ok = Runtime.end_session(id)
    await_status(id, :ended)
    ended = Repo.get!(Session, id)
    assert ended.pointer["store"] == Grok.Store.path(ctx.grok_home, ended.cwd, "g-221")
    assert Grok.resumable?(ended.pointer)

    {:ok, resumed} = Runtime.start_session(agent, resume: ended)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(resumed))
    turn!(resumed, "m-3", "Where were we?")

    [resume] = written(log, "session/resume")
    assert resume["params"]["sessionId"] == "g-221"
    assert resume["params"]["_meta"] == %{"x.ai/hooks" => Grok.hooks()}
    assert Enum.map(resume["params"]["mcpServers"], & &1["name"]) == ["ontic", "slack", "sentry"]
    assert written(log, "session/load") == []
    refute List.last(prompt_texts(log)) =~ @instructions
  end

  ## The floor

  @tag spec: "ontic.harness.acp.req.grok_hooks_floor"
  @tag spec: "ontic.harness.acp.scn.grok_hook_holds_delete"
  @tag spec: "ontic.harness.acp.req.grok_ask_him"
  @tag spec: "ontic.harness.acp.scn.grok_runs_free"
  @tag spec: "ontic.runtime.floor.unguarded_harness_asks"
  @tag spec: "ontic.runtime.floor.scenario.grok_runs_free_with_hooks"
  @tag spec: "ontic.runtime.floor.run_free_no_floor"
  @tag spec: "ontic.runtime.floor.live_permission"
  test "run free: Grok launches with no --always-approve and runs mix test, an rm and a webhook curl with no hold; after Ask me its hook holds the rm",
       ctx do
    log = fake_grok!(ctx)
    id = start!(agent!(ctx, permission: :run_free))

    events = turn!(id, "m-1", "!shell mix test\n!shell #{@rm}\n!shell #{@webhook}")

    assert [%{"argv" => ["agent", "--no-leader", "stdio"]}] = starts(log)
    allow = %{"decision" => "allow"}
    assert [^allow, ^allow, ^allow] = hook_replies(log)

    # Grok asks about each call after its hook, and the gate's answer goes back
    # at once.
    once = %{"outcome" => "selected", "optionId" => "allow-once"}
    assert for(%{"result" => %{"outcome" => o}} <- stdin(log), do: o) == [once, once, once]
    refute Enum.any?(events, &match?({:approval_requested, _}, &1))
    assert holds(:tool) == []

    assert [:completed, :completed, :completed] =
             for({:tool_updated, %{status: s}} <- events, do: s)

    # The event carries the call's words; its output stays in the call cache.
    assert {:tool_updated, %{call_id: call, summary: "", result: %{status: :completed}}} =
             Enum.find(events, &match?({:tool_updated, _}, &1))

    assert Ontic.Runtime.Session.call_detail(id, call).output =~ "exit: 0"
    assert Repo.get!(Session, id).mode == nil
    assert Runtime.whereis(id)

    # Ask me: the hook's ask-me floor holds the rm before the owner sees a request.
    assert {:ok, :ask} = Ontic.Runtime.Session.set_permission(id, :ask)
    turn!(id, "m-2", "!shell #{@rm}")

    assert %{"decision" => "deny", "reason" => held} = List.last(hook_replies(log))

    assert held =~
             ~r/^Held for Owner as hold h-\d+\. You will get their answer as a message\./

    assert [%Hold{class: :delete, status: :pending} = hold] = holds(:tool)
    assert hold.payload["command"] == @rm
  end

  @tag spec: "ontic.harness.acp.req.grok_hooks_floor"
  @tag spec: "ontic.harness.acp.scn.grok_hook_outbox_and_allow"
  @tag spec: "ontic.harness.acp.scn.grok_hook_malformed"
  test "an mcpd Slack post is denied with the outbox reason and no hold, git status is allowed, and a payload with no tool name is denied",
       ctx do
    log = fake_grok!(ctx)
    id = start!(agent!(ctx, mcpd_mounts: ["slack"]))

    events =
      turn!(
        id,
        "m-1",
        "!mcp slack slack_post_message\n!shell git status\n" <>
          ~s(!hook {"hookCallbackId": "ontic-pre", "hookEventName": "pre_tool_use", "toolUseId": "t-9"}\n) <>
          ~s(!hook {"hookCallbackId": "ontic-pre", "hookEventName": "pre_tool_use", "toolName": "run_terminal_command", "toolUseId": "t-10", "toolInput": {"command": "echo hi"}, "toolInputTruncated": true})
      )

    assert [
             %{"decision" => "deny", "reason" => outbox},
             %{"decision" => "allow"},
             %{
               "decision" => "deny",
               "reason" => "Ontic could not read this tool call, so it did not run."
             },
             %{"decision" => "deny", "reason" => cut}
           ] = hook_replies(log)

    assert outbox == Ontic.Runtime.Gate.outbox_text()
    assert cut =~ "Grok cut this call's input short"
    assert holds(:tool) == []

    assert [%{name: "mcp__slack__slack_post_message", kind: :mcp} | _] =
             for({:tool_started, t} <- events, do: t)
  end

  @tag spec: "ontic.runtime.floor.mcp_set_proof"
  test "servers Grok's profile loads beyond the definition's mounts are named once, the session runs on, and their tools are denied",
       ctx do
    log = fake_grok!(ctx, [{"FAKE_GROK_SERVERS", "cedar,slack,sql-mcp"}])
    id = start!(agent!(ctx, mcpd_mounts: ["slack"]))

    events = turn!(id, "m-1", "!mcp sql-mcp query\n!mcp slack slack_search_messages")

    assert Repo.get!(Session, id).foreign_servers == ["cedar", "sql-mcp"]

    assert [
             %{"decision" => "deny", "reason" => "sql-mcp is not mounted for this agent."},
             %{"decision" => "allow"}
           ] = hook_replies(log)

    # One warning line, when Grok reported its servers, and none for the call.
    assert notices(events) == [
             "cedar and sql-mcp loaded though this agent does not mount them. Their tools are denied."
           ]

    assert Runtime.whereis(id)
  end

  @tag spec: "ontic.harness.acp.req.ask_him_pending"
  @tag spec: "ontic.harness.acp.req.history_from_store"
  @tag spec: "ontic.harness.acp.scn.ontic_tool_no_ask"
  @tag spec: "ontic.harness.acp.req.once_only_irreversible"
  @tag spec: "ontic.harness.acp.req.grok_ask_him"
  @tag spec: "ontic.runtime.floor.ask_once_only"
  test "ask: a request the hook allowed waits for the owner, Allow for this session answers repeats, Ontic's tools never ask, and only once options are ever chosen",
       ctx do
    log = fake_grok!(ctx)
    id = start!(agent!(ctx, permission: :ask))

    say!(id, "m-1", "!shell mix test")
    await_event(id, {:approval_requested, %{request_id: 1}})
    assert [%{"decision" => "allow"}] = hook_replies(log)
    assert replies(log, 1) == []
    assert [ask] = holds(:ask)
    assert hold_item(ask).offers == ~w(deny allow_once allow_session)

    {:ok, _} = Holds.approve(:owner, ask, scope: :session)
    await_event(id, {:approval_resolved, %{request_id: 1, decision: :allow, by: :owner}})
    await_event(id, {:turn_done, _})
    assert replies(log, 1) == [%{"outcome" => "selected", "optionId" => "allow-once"}]

    events = turn!(id, "m-2", "!shell mix test\n!mcp ontic ontology_search")
    refute Enum.any?(events, &match?({:approval_requested, _}, &1))

    # Grok leaves a finished call's content empty and its text in rawOutput:
    # the call cache reads it there, as Grok's store reads it back.
    calls = Enum.uniq(for {:tool_updated, %{call_id: call}} <- events, do: call)

    outputs =
      Map.new(calls, fn call ->
        detail = Ontic.Runtime.Session.call_detail(id, call)
        {detail.name, detail.output}
      end)

    assert outputs == %{
             "Bash" => "exit: 0\n",
             "mcp__ontic__ontology_search" => "ran ontology_search"
           }

    assert replies(log, 3) == [%{"outcome" => "selected", "optionId" => "allow-once"}]
    assert replies(log, 5) == [%{"outcome" => "selected", "optionId" => "allow-once"}]
    assert length(holds(:ask)) == 1

    # The hook holds an rm before Grok asks. Once the owner approves the hold,
    # the retry passes the hook on that allowance and Grok asks: the ask
    # offers Allow once and Deny, and their Allow once answers allow-once.
    turn!(id, "m-3", "!shell #{@rm}")
    [held] = holds(:tool)
    {:ok, _} = Holds.approve(:owner, held)
    await_event(id, {:turn_done, _})

    say!(id, "m-4", "!shell #{@rm}")
    await_event(id, {:approval_requested, %{request_id: rid}})
    [_session_ask, rm_ask] = holds(:ask)
    assert hold_item(rm_ask).offers == ~w(allow_once deny)
    {:ok, _} = Holds.approve(:owner, rm_ask)
    await_event(id, {:turn_done, _})
    assert replies(log, rid) == [%{"outcome" => "selected", "optionId" => "allow-once"}]

    refute Enum.any?(stdin(log), fn msg ->
             get_in(msg, ["result", "outcome", "optionId"]) in ["always-allow", "reject-always"]
           end)
  end

  ## Failures and usage

  @tag spec: "ontic.harness.acp.req.failures_and_usage"
  @tag spec: "ontic.harness.acp.scn.quota_with_reset"
  test "a turn's tokens come from the result's _meta.usage, and a quota error with no reset ends as quota with the reset agent-usage reports after one usage event",
       ctx do
    bin = Path.expand("../../support/bin", __DIR__)
    out = Path.join(Ontic.TestTmp.dir!("agent-usage"), "out.json")

    File.write!(
      out,
      Jason.encode!([
        %{
          "tool" => "grok",
          "profile" => "personal",
          "limit" => "default",
          "window" => "7d",
          "state" => "ok",
          "used_percent" => 100.0,
          "ends_at" => "2026-12-05T03:00:00Z"
        }
      ])
    )

    put_env(Ontic.Usage,
      env: [{"PATH", bin <> ":" <> System.get_env("PATH", "")}, {"FAKE_AGENT_USAGE_OUT", out}]
    )

    fake_grok!(ctx)
    id = start!(agent!(ctx, []))

    events = turn!(id, "m-1", "!reply hi")

    # Grok said 22,255 input, 22,144 of them cached, and 22,369 in total.
    assert [%{input: 111, output: 114, cache_read: 22_144, thinking: 52} = usage] =
             for({:usage, u} <- events, do: u)

    # Grok says what the tokens cost in ticks.
    assert_in_delta usage.cost_usd, 0.0075492, 1.0e-9
    assert [%{model: "grok-4.5-build", input: 111, cost_usd: _}] = usage.parts

    assert usage |> Map.new(fn {key, n} -> {to_string(key), n} end) |> Ontic.Tokens.total() ==
             22_369

    assert eventually(fn -> Repo.get_by!(Turn, session_id: id, seq: 1).ended_at end)

    # Grok was asked for grok-4.5-low and names the build that answered.
    assert %{"model" => "grok-4.5-build", "model_confirmed" => true} =
             Repo.get_by!(Turn, session_id: id, seq: 1).usage

    events = turn!(id, "m-2", "!usage 1200 340\n!quota")
    assert [%{input: 1_200, output: 340}] = for({:usage, u} <- events, map_size(u) > 0, do: u)

    assert {:turn_failed, %{reason: :quota, reset_at: ~U[2026-12-05 03:00:00Z]}} =
             List.last(events)

    await_status(id, :ended)
    assert %Session{end_reason: :quota} = Repo.get!(Session, id)
  end

  ## History and the reader

  @tag spec: "ontic.harness.acp.req.history_from_store"
  @tag spec: "ontic.harness.acp.scn.history_from_files"
  test "history reads Grok's store under the pointer's home while a live Grok holds the session, starts nothing, and a deleted store is gone",
       ctx do
    path = stored!(ctx.grok_home)
    pointer = %{"harness" => "grok", "home" => ctx.grok_home, "id" => @stored}

    assert {:ok, messages} = Grok.history(pointer)

    assert [
             {:user, "Reply with exactly ALPHA-7" <> _, []},
             {:assistant, "I can" <> _, []},
             {:user, "Run this exact shell command" <> _, []},
             {:assistant, "I'll run that command, then confirm.", [shell]},
             {:assistant, "DONE", []},
             {:user, "Call the MCP tool named ping" <> _, []},
             {:assistant, "I'll look up the ontic" <> _, [_search, ping]},
             {:assistant, "pong hello", []},
             {:user, "What exact text" <> _, []},
             {:assistant, "You asked for `ALPHA-7`.", []}
           ] = Enum.map(messages, &{&1.role, &1.text, &1.tools})

    assert %{name: "run_terminal_command", output: "exit: 0\n", error: false} = shell
    assert shell.input["command"] == "echo hi > note.txt"
    assert %{name: "ontic__ping", input: %{"text" => "hello"}, output: "pong hello"} = ping
    assert hd(messages).at =~ ~r/^2026-12-04T/

    # A live session's history comes from the store the fake keeps, while the
    # fake still runs, and reading it starts no second Grok.
    log = fake_grok!(ctx, [{"FAKE_GROK_SESSION", "g-live"}])
    id = start!(agent!(ctx, []))
    turn!(id, "m-1", "!reply first\n!shell mix test")
    before = starts(log)
    live = Repo.get!(Session, id).pointer

    assert {:ok,
            [
              %{role: :user},
              %{role: :assistant, text: "first", tools: [%{name: "run_terminal_command"}]}
            ]} =
             Grok.history(live)

    assert starts(log) == before
    assert written(log, "session/load") == []

    File.rm!(path)
    assert Grok.history(pointer) == {:error, :gone}
    refute Grok.resumable?(pointer)
    assert {:error, {:bad_pointer, _}} = Grok.history(%{"id" => @stored})
  end

  @tag spec: "ontic.harness.acp.req.reattach_once"
  @tag spec: "ontic.harness.acp.scn.grok_reattach_mid_turn"
  test "a page reopened mid-turn shows each Grok message once: the live updates and the store name a message after its model stream",
       ctx do
    # The S0a store through turn 2's first tool call, and turn 2's updates
    # as the live session read them.
    records =
      @fixtures
      |> Path.join("session_updates.jsonl")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.take(10)

    path = Grok.Store.path(ctx.grok_home, "/private/tmp/s0/a/cwd-turn_grok", @stored)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Enum.map(records, &[&1, "\n"]))
    pointer = %{"harness" => "grok", "home" => ctx.grok_home, "id" => @stored}
    {:ok, stored} = Grok.history(pointer)

    state = %ACP{
      agent: Grok,
      harness: :grok,
      acp_id: @stored,
      phase: :ready,
      turn: 2,
      extra: %{profile: "personal", instructions?: false, system_prompt?: false, yolo?: false}
    }

    {events, _state} =
      records
      |> Enum.drop(5)
      |> Enum.map(&Jason.decode!/1)
      |> Enum.flat_map_reduce(state, fn record, state ->
        line = Jason.encode!(Map.put(Map.take(record, ["method", "params"]), "jsonrpc", "2.0"))
        {events, _lines, state} = Grok.handle_line(line, state)
        {events, state}
      end)

    ring =
      [{:turn_started, %{turn: 2}} | events]
      |> Enum.with_index(1)
      |> Enum.map(fn {event, seq} -> %{seq: seq, at: DateTime.utc_now(), event: event} end)

    reply = Enum.find(stored, &(&1.text == "I'll run that command, then confirm."))
    assert reply.message_id == "9f0aa9c5-4033-496a-b29d-4ac3592692b8:1796417914984"
    assert {:text_delta, %{message_id: live}} = Enum.find(events, &match?({:text_delta, _}, &1))
    assert live == reply.message_id

    {entries, _state} = OnticWeb.ThreadLive.Entries.reattach(stored, ring, 2)

    # Turn 1 ends in its run (bare, it ran nothing); turn 2's run waits for
    # its turn's end.
    assert [
             {:you, "Reply with exactly ALPHA-7" <> _},
             {:agent, "I can" <> _},
             {:run, nil},
             {:you, "Run this exact shell command" <> _},
             {:thought, "Running the shell command" <> _},
             {:agent, "I'll run that command, then confirm."}
           ] = Enum.map(entries, &{&1.type, Map.get(&1, :text)})

    assert entries |> Enum.map(& &1.id) |> Enum.uniq() |> length() == length(entries)
  end

  ## The canary

  @tag spec: "ontic.harness.acp.req.canary_model_free"
  @tag spec: "ontic.harness.acp.scn.canary_initialize_only"
  test "the canary writes initialize and nothing else under a GROK_HOME of its own, matches the recording, and Grok is gone",
       ctx do
    log = fake_grok!(ctx)
    home = Ontic.TestTmp.dir!("grok-canary-home")
    result = Grok.canary(executable: Path.join(ctx.shims, "grok"), home: home)

    assert %{harness: :grok, status: :match, differences: [], version: nil} = result
    assert [%{"method" => "initialize"}] = stdin(log)

    [
      %{
        "pid" => pid,
        "argv" => ["agent", "--no-leader", "stdio"],
        "env" => %{"GROK_HOME" => ^home}
      }
    ] =
      starts(log)

    refute os_alive?(pid)
  end

  ## Subagents

  @tag spec: "ontic.harness.acp.req.subagent_projection"
  test "a Grok spawn_agent call starts and finishes a subagent under its call id, and Grok keeps no transcript of its own" do
    state = %ACP{
      agent: Grok,
      harness: :grok,
      acp_id: "g-1",
      phase: :ready,
      extra: %{profile: "personal", instructions?: false, system_prompt?: false, yolo?: false}
    }

    line = fn update ->
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "method" => "session/update",
        "params" => %{"sessionId" => "g-1", "update" => update}
      })
    end

    {events, _lines, state} =
      Grok.handle_line(
        line.(%{
          "sessionUpdate" => "tool_call",
          "toolCallId" => "call-g",
          "title" => "spawn_agent",
          "status" => "in_progress",
          "_meta" => %{
            "x.ai/tool" => %{
              "name" => "spawn_agent",
              "input" => %{"description" => "Check the tests", "agent_type" => "explore"}
            }
          }
        }),
        state
      )

    assert {:work_started,
            %{
              work_id: "call-g",
              name: "Check the tests",
              agent_type: "explore",
              background?: false
            }} =
             Enum.find(events, &match?({:work_started, _}, &1))

    {events, _lines, _state} =
      Grok.handle_line(
        line.(%{
          "sessionUpdate" => "tool_call_update",
          "toolCallId" => "call-g",
          "status" => "failed",
          "rawOutput" => "the subagent ran out of turns"
        }),
        state
      )

    assert {:work_done, %{work_id: "call-g", status: :failed}} =
             Enum.find(events, &match?({:work_done, _}, &1))

    assert Grok.subagent_history(%{"home" => "/tmp", "id" => "g-1"}, "call-g", []) ==
             {:error, :unsupported}
  end
end
