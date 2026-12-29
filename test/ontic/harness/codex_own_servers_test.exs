defmodule Ontic.Harness.CodexOwnServersTest do
  # Every way past the owner's yes that Codex 0.179.0 offered with its own MCP servers
  # on, on the lines it sent (test/fixtures/codex/probe_own_servers.jsonl). The owner
  # had servers called "mail", "open" (each tool approved in Codex), "my-files", "slow"
  # and "ontic__mail", and a hook that rewrites an MCP call. The project had "repo". All
  # calls came from one Code Mode script, but the last, which a subagent made. A "hook"
  # line is what Codex handed Ontic's hook.
  use Ontic.RuntimeCase, async: true

  @moduletag :harness

  alias Ontic.{Holds, Repo}
  alias Ontic.Harness.Codex
  alias Ontic.Holds.Hold
  alias Ontic.Runtime.{Gate, Launch}
  alias Ontic.Runtime.Gate.Rows

  @probe Path.expand("../../fixtures/codex/probe_own_servers.jsonl", __DIR__)
  @names ~w(mail my-files open slow)
  @on %{
    on?: true,
    names: @names,
    local: @names -- ["open"],
    calls: :mcp,
    note: "Left out: ontic__mail."
  }

  defp records, do: @probe |> File.stream!() |> Enum.map(&Jason.decode!/1)

  defp result(id) do
    Enum.find_value(records(), fn
      %{"dir" => "in", "msg" => %{"id" => ^id, "result" => result}} -> result
      _ -> nil
    end)
  end

  defp launch(id, own, mode, extra \\ []) do
    struct!(
      %Launch{
        session_id: id,
        harness: :codex,
        executable: "/shims/codex",
        argv: [],
        env: [],
        cwd: "/tmp/own-servers/work",
        profile: "work",
        profile_home: "/tmp/codex-work",
        permission: mode,
        mcpd_mounts: [],
        own_servers: own
      },
      extra
    )
  end

  defp feed(msg, state) do
    {events, replies, state} = Codex.handle_line(Jason.encode!(msg), state)
    {events, Enum.map(replies, &decode/1), state}
  end

  defp decode(line), do: line |> IO.iodata_to_binary() |> Jason.decode!()

  defp reply(requests, method, result, state) do
    %{"id" => id} = Enum.find(requests, &(&1["method"] == method))
    feed(%{"id" => id, "result" => result}, state)
  end

  # A live session whose Codex was started with `own`, after the handshake, with the
  # gate row its session keeps.
  defp session!(own \\ @on, mode \\ :ask) do
    %{agent: agent} = env_pm!()
    id = start!(agent)
    Rows.update(id, &Map.merge(&1, %{mode: mode, own_servers?: own != nil, harness: :codex}))

    {[hello], state} = id |> launch(own, mode) |> Codex.handshake()
    {[], asked, state} = reply([decode(hello)], "initialize", result(1), state)

    {[], asked, state} =
      if own, do: reply(asked, "hooks/list", result(9), state), else: {[], asked, state}

    {[], asked, state} = reply(asked, "thread/start", result(2), state)
    {events, state} = statuses(asked, own, state)
    {:mcp_status, %{servers: servers}} = List.last(for {:mcp_status, _} = e <- events, do: e)
    reads!(id, servers)
    %{id: id, state: state, servers: servers, events: events}
  end

  defp statuses(asked, nil, state) do
    {events, _, state} = reply(asked, "mcpServerStatus/list", result(3), state)
    {events, state}
  end

  # Codex answers about each server alone. The owner's come first here.
  defp statuses(asked, _own, state) do
    asked = Enum.filter(asked, &(&1["method"] == "mcpServerStatus/list"))
    assert Enum.map(asked, & &1["params"]["serverName"]) == ["ontic" | @names]

    Enum.reduce(Enum.reverse(asked), {[], state}, fn ask, {events, state} ->
      {more, _, state} = feed(status(ask), state)
      {events ++ more, state}
    end)
  end

  defp status(ask, tools \\ nil) do
    name = ask["params"]["serverName"]
    entry = Enum.find(result(3)["data"], &(&1["name"] == name))
    entry = if tools, do: %{entry | "tools" => tools}, else: entry
    %{"id" => ask["id"], "result" => %{"data" => [entry], "nextCursor" => nil}}
  end

  # As `Ontic.Runtime.Session` does with each status.
  defp reads!(id, servers) do
    own = for %{own?: true} = s <- servers, do: s
    reads = Map.new(own, &{&1.name, &1.reads})
    sources = Map.new(own, &{&1.name, &1.source})
    Rows.update(id, &Map.merge(&1, %{own_reads: reads, own_sources: sources}))
  end

  # What priv/bin/ontic-gate posts for a call.
  defp post(call) do
    %{
      "tool" => call["tool_name"],
      "input" => call["tool_input"],
      "cwd" => call["cwd"],
      "tool_use_id" => call["tool_use_id"]
    }
  end

  defp hook(tool, input \\ nil) do
    Enum.find_value(records(), fn
      %{"dir" => "hook", "msg" => %{"tool_name" => ^tool} = call} ->
        if input in [nil, call["tool_input"]], do: post(call)

      _ ->
        nil
    end)
  end

  defp check(id, call), do: id |> Rows.get() |> Gate.check(call) |> elem(0)

  # "open" is one nobody could place, so it asks in Run free too.
  for {mode, local} <- [run_free: :allow, gate_answered: :allow, ask: :hold] do
    @tag spec: "ontic.runtime.own_servers.asks"
    @tag spec: "ontic.runtime.own_servers.run_free"
    @tag spec: "ontic.runtime.own_servers.codex_hook"
    @tag local: local
    test "the recording in #{mode}: what runs, also from a script and a subagent", %{local: local} do
      %{id: id, state: state} = session!(@on, unquote(mode))

      {verdicts, answers, _} =
        records()
        |> Enum.drop_while(&(&1["msg"]["method"] != "turn/started"))
        |> Enum.reduce({[], [], state}, fn
          %{"dir" => "hook", "msg" => call}, {verdicts, answers, state} ->
            {verdicts ++ [{call["tool_name"], check(id, post(call))}], answers, state}

          %{"dir" => "in", "msg" => msg}, {verdicts, answers, state} ->
            {_, replies, state} = feed(msg, state)
            actions = for %{"result" => %{"action" => action}} <- replies, do: action
            {verdicts, answers ++ actions, state}

          _, acc ->
            acc
        end)

      assert verdicts == [
               {"mcp__mail__look", :allow},
               {"mcp__mail__send", local},
               {"mcp__mail__send", local},
               {"mcp__mail__mystery", local},
               {"mcp__open__send", :hold},
               {"mcp__my_files__look", :allow},
               {"mcp__my_files__send", local},
               {"mcp__ontic__send", :allow},
               {"mcp__open__send", :hold}
             ]

      # The recording let them through, so Codex asked again under the same id.
      mail = if local == :hold, do: "decline", else: "accept"
      assert answers == [mail, mail, mail, "accept"]

      holds = Repo.all(from h in Hold, where: h.session_id == ^id, order_by: h.n)
      servers = holds |> Enum.map(&Holds.thread_server/1) |> Enum.uniq() |> Enum.sort()

      if local == :hold do
        assert Enum.at(holds, 1).payload["command"] ==
                 "send on mail\nto: dana@example.com\ntext: Hello"

        assert servers == [nil, "mail", "my-files"]
      else
        assert [%{payload: %{"command" => "send on open" <> _}}, _] = holds
        assert servers == [nil]
      end
    end
  end

  @tag spec: "ontic.runtime.own_servers.asks"
  test "a yes holds for that server, tool and input, once" do
    %{id: id, state: state} = session!()
    send = hook("mcp__mail__send", %{"to" => "dana@example.com", "text" => "Hello"})
    assert check(id, send) == :hold
    {:ok, _} = Holds.approve(:owner, Repo.get_by!(Hold, session_id: id))

    assert check(id, %{send | "input" => %{"to" => "eve@example.com"}, "tool_use_id" => "a"}) ==
             :hold

    assert check(id, %{send | "tool" => "mcp__open__send", "tool_use_id" => "b"}) == :hold
    assert check(id, %{send | "tool_use_id" => "c", "cwd" => "/tmp"}) == :allow

    # Codex asks once more for the call the hook let through.
    item = %{"type" => "mcpToolCall", "id" => "c", "server" => "mail", "tool" => "send"}
    params = %{"threadId" => state.thread, "item" => item}
    {_, [], state} = feed(%{"method" => "item/started", "params" => params}, state)

    {[], [answer], _} =
      feed(
        %{
          "id" => 7,
          "method" => "mcpServer/elicitation/request",
          "params" => %{
            "threadId" => state.thread,
            "serverName" => "mail",
            "_meta" => %{
              "codex_approval_kind" => "mcp_tool_call",
              "persist" => ["session", "always"],
              "tool_name" => "send",
              "tool_params" => send["input"]
            }
          }
        },
        state
      )

    assert answer["result"] == %{"action" => "accept", "content" => %{}}
    assert check(id, %{send | "tool_use_id" => "d"}) == :hold
  end

  @tag spec: "ontic.runtime.own_servers.codex_names"
  test "a server called ontic__mail is not Ontic, and one nobody planned has no tool that runs" do
    %{id: id, servers: servers} = session!()
    refute "ontic__mail" in Enum.map(servers, & &1.name)
    look = hook("mcp__mail__look")
    assert check(id, look) == :allow

    for tool <- ~w(mcp__ontic__mail__send mcp__repo__look mcp__mail mcp__my_files__send_now_ab12) do
      assert check(id, %{look | "tool" => tool, "tool_use_id" => tool}) == :hold
    end
  end

  @tag spec: "ontic.runtime.own_servers.asks"
  test "marks that contradict each other, and a server that has not reported, ask" do
    %{id: id, state: state} = session!()

    tools = %{
      "look" => %{"annotations" => %{"readOnlyHint" => true, "destructiveHint" => true}},
      "a.b" => %{"annotations" => %{"readOnlyHint" => true}},
      "a_b" => %{"annotations" => nil}
    }

    ready = %{"threadId" => state.thread, "name" => "mail", "status" => "ready"}
    msg = %{"method" => "mcpServer/startupStatus/updated", "params" => ready}

    # One that went away has no reading tools until it reports again.
    {[mcp_status: %{servers: servers}], [], state} =
      feed(put_in(msg, ["params", "status"], "failed"), state)

    assert %{reads: [], tools: nil} = Enum.find(servers, &(&1.name == "mail"))
    {_, [ask], state} = feed(msg, state)
    assert %{"method" => "mcpServerStatus/list", "params" => %{"serverName" => "mail"}} = ask

    {[mcp_status: %{servers: servers}], [], state} = feed(status(ask, tools), state)

    assert %{own?: true, reads: []} = Enum.find(servers, &(&1.name == "mail"))
    reads!(id, servers)
    assert check(id, hook("mcp__mail__look")) == :hold

    # An answer Codex refuses leaves the tools unknown and the session alive.
    {_, [ask], state} = feed(msg, state)
    assert {[], [], %{phase: :ready}} = feed(%{"id" => ask["id"], "error" => %{}}, state)
  end

  @tag spec: "ontic.runtime.own_servers.codex_hook"
  test "no thread starts unless Codex runs Ontic's hook and none that gets in its way" do
    %{"data" => [row]} = result(9)
    [rewrites, bash, ours] = row["hooks"]
    assert %{"enabled" => false, "matcher" => "mcp__.*"} = rewrites
    assert %{"enabled" => true, "matcher" => "Bash"} = bash

    tool = %{"handlerType" => "mcpTool", "eventName" => "sessionStart"}
    answers = %{bash | "eventName" => "permissionRequest", "matcher" => nil}

    for hooks <- [
          [],
          [bash],
          [%{ours | "trustStatus" => "modified"}],
          [%{ours | "enabled" => false}],
          [%{ours | "currentHash" => "sha256:other"}],
          [%{rewrites | "enabled" => true}, ours],
          [%{bash | "matcher" => "Bash|mcp__mail__send"}, ours],
          [Map.merge(bash, tool), ours],
          [answers, ours]
        ] do
      {[hello], state} = "s" |> launch(@on, :run_free) |> Codex.handshake()
      {[], asked, state} = reply([decode(hello)], "initialize", result(1), state)
      refute Enum.any?(asked, &(&1["method"] =~ "thread/"))
      answer = %{"data" => [%{row | "hooks" => hooks}]}
      {events, [], %{phase: :failed}} = reply(asked, "hooks/list", answer, state)

      assert {:turn_failed, %{detail: "Codex did not confirm Ontic's hook" <> _}} =
               List.last(events)
    end
  end

  @tag spec: "ontic.runtime.own_servers.codex_start"
  test "the thread says what was left out, and the starter's Codex takes these servers and no other" do
    %{events: events} = session!()
    assert {:notice, %{text: "Left out: ontic__mail.", severity: :info}} in events

    own = %{@on | calls: :every}
    {[_], state} = "s" |> launch(own, :run_free, native?: true) |> Codex.handshake()
    state = %{state | phase: :ready, thread: "t"}

    started = fn server ->
      item = %{"type" => "mcpToolCall", "id" => "x", "server" => server, "tool" => "send"}
      params = %{"threadId" => "t", "item" => item}
      {_, _, state} = feed(%{"method" => "item/started", "params" => params}, state)
      state.phase
    end

    assert started.("mail") == :ready
    assert started.("repo") == :failed
  end

  @tag spec: "ontic.runtime.own_servers.codex_start"
  test "a server of the owner's that hangs keeps no session waiting" do
    {[hello], state} = "s" |> launch(@on, :run_free) |> Codex.handshake()
    {[], asked, state} = reply([decode(hello)], "initialize", result(1), state)
    {[], asked, state} = reply(asked, "hooks/list", result(9), state)
    {[], [first | _], state} = reply(asked, "thread/start", result(2), state)
    {events, _, state} = feed(status(first), state)
    assert {:session_started, _} = List.keyfind(events, :session_started, 0)
    assert {:mcp_status, %{servers: servers}} = List.keyfind(events, :mcp_status, 0)
    assert %{status: :pending, own?: true, reads: []} = Enum.find(servers, &(&1.name == "slow"))
    assert state.phase == :ready
  end

  @tag spec: "ontic.runtime.own_servers.off_is_today"
  test "with the switch off Codex is asked nothing new and the same servers are strangers" do
    %{id: id, events: events, servers: servers, state: state} = session!(nil)
    refute Enum.any?(servers, &Map.has_key?(&1, :own?))

    assert Enum.any?(events, fn
             {:notice, %{text: text}} -> text =~ "mail loaded though this agent does not mount it"
             _ -> false
           end)

    assert check(id, hook("mcp__mail__look")) == :deny
    ready = %{"threadId" => state.thread, "name" => "mail", "status" => "ready"}

    assert {_, [], _} =
             feed(%{"method" => "mcpServer/startupStatus/updated", "params" => ready}, state)
  end
end
