defmodule Ontic.Harness.ContextFillTest do
  # How full the context is, as each program says it in its recorded lines.
  use ExUnit.Case, async: true

  @moduletag :harness
  @moduletag spec: "ontic.runtime.session.req.context_fill"

  alias Ontic.Harness.{Antigravity, Claude, Codex, Grok}
  alias Ontic.Runtime.Launch
  alias Ontic.Sessions.Fill

  @fixtures Path.expand("../../fixtures", __DIR__)
  @now ~U[2027-01-02 11:00:00.000000Z]

  setup do: Ontic.TestEnv.mark_async()

  defp records(name) do
    for line <- @fixtures |> Path.join(name) |> File.stream!(), do: Jason.decode!(line)
  end

  defp printed(name), do: for(%{"dir" => "in", "msg" => msg} <- records(name), do: msg)

  defp launch(harness, attrs \\ %{}) do
    struct!(
      %Launch{
        session_id: "0193f1c2-7a4e-7b10-9c3d-5e6f7a8b9c0d",
        harness: harness,
        executable: "/shims/program",
        argv: [],
        env: [],
        cwd: "/tmp/ontic-work",
        profile: "personal",
        profile_home: "/tmp/home",
        permission: :ask,
        instructions: "",
        mcpd_mounts: []
      },
      attrs
    )
  end

  # The events of `msgs`, and the state after them.
  defp feed(module, msgs, state) do
    Enum.flat_map_reduce(msgs, state, fn msg, state ->
      {events, _lines, state} = module.handle_line(Jason.encode!(msg), state)
      {events, state}
    end)
  end

  defp fills(events), do: for({:fill, fill} <- events, do: fill)

  defp last(events), do: events |> fills() |> Enum.reduce(nil, &Fill.put(&2, &1, @now))

  describe "Claude" do
    defp claude, do: :claude |> launch() |> Claude.handshake() |> elem(1)

    defp claude_step(name, event, more \\ %{}),
      do:
        Map.merge(
          %{
            "type" => "stream_event",
            "parent_tool_use_id" => nil,
            "api_message_id" => name,
            "event" => event
          },
          more
        )

    test "the last of two requests stands, with its parts and the window of its model" do
      {events, _state} = feed(Claude, printed("claude/drop_to_ask.jsonl"), claude())
      requests = for %{used: _} = fill <- fills(events), do: fill

      assert length(requests) > 1
      for fill <- requests, do: assert(fill.input + fill.cached + fill.output == fill.used)

      fill = last(events)
      assert %{"used" => used, "window" => 1_000_000} = fill
      assert used == List.last(requests).used
      assert used < requests |> Enum.map(& &1.used) |> Enum.sum()
    end

    test "what was written to the cache is input, and a start stands in for what the end leaves out" do
      start = %{
        "type" => "message_start",
        "message" => %{
          "id" => "m",
          "model" => "claude-opus-5-6",
          "usage" => %{
            "input_tokens" => 2,
            "cache_creation_input_tokens" => 70,
            "cache_read_input_tokens" => 30_462,
            "output_tokens" => 1
          }
        }
      }

      ended = %{"type" => "message_delta", "delta" => %{}, "usage" => %{"output_tokens" => 110}}

      {events, state} =
        feed(Claude, [claude_step("m", start), claude_step("m", ended)], claude())

      assert fills(events) == [%{used: 30_644, input: 72, cached: 30_462, output: 110}]

      child = %{"parent_tool_use_id" => "toolu_1"}

      {events, _state} =
        feed(Claude, [claude_step("c", start, child), claude_step("c", ended, child)], state)

      assert events == []
    end

    test "it says when it compacts on its own, unless that is off or it does not know" do
      answer = fn response ->
        %{
          "type" => "control_response",
          "response" => Map.put(response, "request_id", "ontic-context")
        }
      end

      hello = %{
        "type" => "control_response",
        "response" => %{"subtype" => "success", "request_id" => "ontic-1", "response" => %{}}
      }

      {[], state} = feed(Claude, [hello], claude())
      said = &%{"subtype" => "success", "response" => &1}
      on = %{"autoCompactThreshold" => 567_000, "isAutoCompactEnabled" => true}

      assert {[fill: %{auto_compact_at: 567_000}], _} = feed(Claude, [answer.(said.(on))], state)

      assert {[fill: %{auto_compact_at: nil}], _} =
               feed(Claude, [answer.(said.(%{on | "isAutoCompactEnabled" => false}))], state)

      assert {[], _} =
               feed(Claude, [answer.(%{"subtype" => "error", "error" => "unknown"})], state)
    end

    test "a compaction without an id says that its id is made up" do
      line = %{
        "type" => "system",
        "subtype" => "compact_boundary",
        "compact_metadata" => %{"trigger" => "auto", "pre_tokens" => 178_204}
      }

      assert {[compacted: %{made_up_id?: true, pre_tokens: 178_204}], _} =
               feed(Claude, [line], claude())

      assert {[compacted: info], _} = feed(Claude, [Map.put(line, "uuid", "c-1")], claude())
      assert info == %{message_id: "c-1", trigger: :auto, pre_tokens: 178_204}
    end
  end

  describe "Codex" do
    # The state after the handshake of a recording, which names the thread.
    defp codex do
      {_, state} = :codex |> launch() |> Codex.handshake()
      %{state | thread: "thr_01"}
    end

    defp codex_usage(usage, thread \\ "thr_01"),
      do: %{
        "method" => "thread/tokenUsage/updated",
        "params" => %{"threadId" => thread, "turnId" => "turn_1", "tokenUsage" => usage}
      }

    # A rollout's line as the app server sends it.
    defp sent(%{"payload" => %{"type" => "token_count", "info" => info}}) do
      codex_usage(%{
        "total" => camel(info["total_token_usage"]),
        "last" => camel(info["last_token_usage"]),
        "modelContextWindow" => info["model_context_window"]
      })
    end

    defp sent(%{"payload" => %{"type" => "item_completed", "item" => item}}) do
      item = %{item | "type" => "contextCompaction"}
      %{"method" => "item/completed", "params" => %{"threadId" => "thr_01", "item" => item}}
    end

    defp camel(counts) do
      Map.new(counts, fn {key, n} ->
        [first | rest] = String.split(key, "_")
        {first <> Enum.map_join(rest, &String.capitalize/1), n}
      end)
    end

    test "two turns keep the last request, and a subagent's changes nothing" do
      usage =
        for %{"method" => "thread/tokenUsage/updated"} = msg <-
              printed("codex/usage_two_turns.jsonl"),
            do: msg

      {events, state} = feed(Codex, usage, codex())

      assert %{"used" => 4_000, "input" => 1_500, "cached" => 2_000, "output" => 500} =
               fill = last(events)

      assert fill["window"] == 258_400

      child = usage |> hd() |> put_in(["params", "threadId"], "thr_child")
      {events, _state} = feed(Codex, [child], state)
      assert fills(events) == []
    end

    test "a recorded compaction went from 240,342 to 29,599, told before it was done" do
      lines = "codex/rollouts/compaction_token_counts.jsonl" |> records() |> Enum.map(&sent/1)
      {before, [reset, done, next]} = Enum.split(lines, 2)

      {events, state} = feed(Codex, before, codex())
      assert %{"used" => 240_342, "input" => 7_174, "cached" => 232_800} = fill = last(events)

      {events, state} = feed(Codex, [reset], state)
      assert [%{used: 29_599} = left] = fills(events)
      fill = Fill.put(fill, left, @now)
      assert Map.keys(fill) == ~w(at used window)

      {events, state} = feed(Codex, [done], state)
      assert [compacted: %{pre_tokens: 240_342, post_tokens: 29_599, message_id: _}] = events

      {events, _state} = feed(Codex, [next], state)
      assert [%{used: 27_172, input: 17_043, cached: 9_856, output: 273}] = fills(events)
    end
  end

  describe "Antigravity" do
    defp agy, do: :antigravity |> launch() |> Antigravity.handshake() |> elem(1)

    test "the parts of each request are what its turn grew by" do
      {events, _state} = feed(Antigravity, printed("antigravity/probe_own_workflow.jsonl"), agy())
      [opened | requests] = fills(events)

      # 0 before the first request is no reading.
      assert opened == %{window: 1_048_576}
      for fill <- requests, do: assert(fill.input + fill.cached + fill.output == fill.used)
      assert %{"used" => 19_857, "output" => 238, "window" => 1_048_576} = last(events)
    end

    test "a resumed session keeps the reading it had" do
      {events, _state} =
        feed(Antigravity, printed("antigravity/probe_ow_resume_resume.jsonl"), agy())

      [opened | _later] = fills(events)
      kept = Fill.put(nil, %{used: 28_780, window: 1_048_576}, @now)
      assert Fill.put(kept, opened, DateTime.add(@now, 60)) == kept
    end

    test "without the turn's own counts only the total is known" do
      {events, _state} =
        feed(Antigravity, printed("antigravity/probe_ag_helper_reads_parent.jsonl"), agy())

      assert %{"used" => 25_413} = fill = last(events)
      refute is_map_key(fill, "input")
    end
  end

  test "Grok's store has the total when a turn ends, and nothing is said without it" do
    home = Ontic.TestTmp.dir!("grok-fill")
    {_, state} = :grok |> launch(%{profile_home: home}) |> Grok.handshake()
    state = %{state | acp_id: "g-1", phase: :ready, pending: %{9 => {"session/prompt", nil}}}
    result = %{"jsonrpc" => "2.0", "id" => 9, "result" => %{"stopReason" => "end_turn"}}

    assert {events, _} = feed(Grok, [result], state)
    assert fills(events) == []

    dir = home |> Grok.Store.path("/tmp/ontic-work", "g-1") |> Path.dirname()
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "signals.json"),
      Jason.encode!(%{contextTokensUsed: 215_040, contextWindowTokens: 256_000})
    )

    assert {[{:fill, %{used: 215_040, window: 256_000}} | _], _} = feed(Grok, [result], state)
  end
end
