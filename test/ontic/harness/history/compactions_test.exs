defmodule Ontic.Harness.History.CompactionsTest do
  # The compactions and the summaries that each program's own files hold.
  use ExUnit.Case, async: true

  @moduletag :harness

  import Ontic.ClaudeTranscript, only: [prompt: 2, said: 3, write!: 1]

  alias Ontic.CompactionStores, as: Stores
  alias Ontic.Harness.ACP.AgyStore
  alias Ontic.Harness.Grok.Store, as: GrokStore
  alias Ontic.Harness.History.Claude, as: ClaudeHistory
  alias Ontic.Harness.History.Codex, as: CodexHistory
  alias Ontic.Harness.{Antigravity, Grok}
  alias Ontic.Runtime.Launch

  @at ~U[2027-01-02 08:00:00Z]

  setup do: Ontic.TestEnv.mark_async()

  setup do: %{home: Ontic.TestTmp.dir!("compactions")}

  defp sizes(found),
    do: Enum.map(found, &{&1.message_id, &1[:trigger], &1.pre_tokens, &1.post_tokens})

  @tag spec: "ontic.harness.claude.req.compaction"
  test "Claude: each boundary with the size the next reply of the conversation started with" do
    boundary = fn id, trigger ->
      %{
        "type" => "system",
        "subtype" => "compact_boundary",
        "uuid" => id,
        "timestamp" => "2027-01-02T08:00:00Z",
        "compactMetadata" => %{"trigger" => trigger, "preTokens" => 182_400}
      }
    end

    reply = fn usage, more ->
      "a-1"
      |> said("Done.", "2027-01-02T08:01:00Z")
      |> put_in(["message", "usage"], usage)
      |> Map.merge(more)
    end

    {_id, pointer} =
      write!([
        prompt("Count.", "2027-01-02T07:59:00Z"),
        boundary.("cb-1", "auto"),
        reply.(%{"input_tokens" => 9}, %{"isSidechain" => true}),
        reply.(%{"input_tokens" => 4, "cache_read_input_tokens" => 24_000}, %{}),
        reply.(%{"input_tokens" => 90_000}, %{}),
        boundary.("cb-2", "manual")
      ])

    assert {:ok, found} = ClaudeHistory.compactions(pointer)
    assert sizes(found) == [{"cb-1", :auto, 182_400, 24_004}, {"cb-2", :manual, 182_400, nil}]
    assert ClaudeHistory.compactions(%{pointer | "id" => "gone"}) == {:error, :gone}
  end

  @tag spec: "ontic.harness.codex.req.compaction"
  test "Codex: the token counts around it say its sizes, and no summary can be read", %{
    home: home
  } do
    thread = "00000000-0000-7000-8000-000000000001"
    file = Path.join(home, "sessions/2027/01/02/rollout-2027-01-02T11-00-00-#{thread}.jsonl")
    File.mkdir_p!(Path.dirname(file))
    File.cp!("test/fixtures/codex/rollouts/compaction_token_counts.jsonl", file)
    pointer = %{"home" => home, "id" => thread}

    assert {:ok, [one]} = CodexHistory.compactions(pointer)
    assert %{pre_tokens: 240_342, post_tokens: 29_599, at: "2027-01-02T11:23:38.699Z"} = one
    assert CodexHistory.compaction(pointer, one.message_id) == {:error, :encrypted}
  end

  describe "Grok" do
    @describetag spec: "ontic.harness.acp.req.compaction"

    test "counts what completed, and tells its own from /compact", %{home: home} do
      pointer = Stores.grok!(home, "g-1", [{0, :auto}, {600, :manual}])

      failed = %{"sessionUpdate" => "auto_compact_failed", "error" => "oom"}
      later = DateTime.add(@at, 900)

      lines = [
        Stores.grok_line("g-1", later, Stores.started(180_000)),
        Stores.grok_line("g-1", later, failed),
        Stores.grok_line("g-1", later, Stores.completed(nil, 30_000))
      ]

      File.write!(pointer["store"], lines, [:append])

      assert {:ok, found} = GrokStore.compactions(pointer)

      assert sizes(found) == [
               {"g-1:0", :auto, 178_204, 34_118},
               {"g-1:1", :manual, 178_204, 34_118},
               {"g-1:2", :manual, nil, 30_000}
             ]

      # The divider has the same id from any part of the file, and no other reader sees one.
      assert {:ok, messages} = GrokStore.read(pointer)
      assert for(%{role: :compaction} = m <- messages, do: m.message_id) == ~w(g-1:0 g-1:1 g-1:2)
      size = File.stat!(pointer["store"]).size
      half = pointer["store"] |> File.stream!() |> Enum.take(3) |> Enum.join() |> byte_size()
      assert {:ok, slice} = GrokStore.read_slice(pointer, half, size)
      assert for(%{role: :compaction} = m <- slice, do: m.message_id) == ~w(g-1:1 g-1:2)

      decoded =
        for line <- File.stream!(pointer["store"]), r = GrokStore.decode_line(line, 0), do: r

      refute Enum.any?(GrokStore.fold(decoded, "g-1"), &(&1.role == :compaction))
    end

    test "a summary is the curated part of its own segment", %{home: home} do
      pointer = Stores.grok!(home, "g-1", [{0, :auto}, {600, :manual}])
      assert {:ok, found} = GrokStore.compaction(pointer, "g-1:1")
      assert found.summary == "## Goal\nCount the slots of segment 1."
      assert %{trigger: :manual, pre_tokens: 178_204, post_tokens: 34_118} = found

      assert {:ok, %{summary: "## Goal\nCount the slots of segment 0."}} =
               GrokStore.compaction(pointer, "g-1:0")
    end

    test "no id leads to another session's file or out of the folder", %{home: home} do
      pointer = Stores.grok!(home, "g-1", [{0, :auto}])
      other = Stores.grok!(home, "g-2", [{0, :auto}, {600, :auto}])
      own = Path.dirname(pointer["store"])
      theirs = Path.dirname(other["store"])

      for id <-
            ~w(g-2:0 g-2:1 g-1:1 g-1:00 g-1:-1 g-1:0.0 g-1 0 g-1:../0 ../g-2:0 g-1:../../g-2/compaction/segment_000) do
        assert GrokStore.compaction(pointer, id) == {:error, :gone}, id
      end

      segment = Stores.segment(own, 0)
      File.rm!(segment)
      assert GrokStore.compaction(pointer, "g-1:0") == {:error, :gone}

      File.ln_s!(Stores.segment(theirs, 0), segment)
      assert GrokStore.compaction(pointer, "g-1:0") == {:error, :gone}

      # A link to a file of its own folder is not what Grok wrote either.
      File.rm!(segment)
      File.write!(Path.join(own, "notes.md"), Stores.segment_md(0, @at))
      File.ln_s!("../notes.md", segment)
      assert GrokStore.compaction(pointer, "g-1:0") == {:error, :gone}

      File.rm_rf!(Path.join(own, "compaction"))
      File.ln_s!(Path.join(theirs, "compaction"), Path.join(own, "compaction"))
      assert GrokStore.compaction(pointer, "g-1:0") == {:error, :gone}
    end

    test "a segment of another compaction is no summary of this one", %{home: home} do
      pointer = Stores.grok!(home, "g-1", [{0, :auto}, {600, :auto}])
      dir = Path.dirname(pointer["store"])
      # Grok skipped the first, so the first file is that of the second.
      File.rename!(Stores.segment(dir, 1), Stores.segment(dir, 0))
      assert GrokStore.compaction(pointer, "g-1:0") == {:error, :gone}
      assert GrokStore.compaction(pointer, "g-1:1") == {:error, :gone}
    end

    test "live, it has the number its store gives it, also when the store has it already", %{
      home: home
    } do
      Stores.grok!(home, "g-1", [{0, :auto}, {600, :manual}])
      {_, state} = :grok |> launch(home) |> Grok.handshake()
      state = %{state | acp_id: "g-1", phase: :ready}

      tell = fn update, after_s, state ->
        line = "g-1" |> Stores.grok_line(DateTime.add(@at, after_s), update)
        {events, _lines, state} = Grok.handle_line(line, state)
        {events, state}
      end

      {[], auto} = tell.(Stores.started(178_204), 600, state)
      assert {[{:compacted, info}], _state} = tell.(Stores.completed(178_204, 34_118), 600, auto)

      assert %{message_id: "g-1:1", trigger: :auto, pre_tokens: 178_204, post_tokens: 34_118} =
               info

      assert info.at == "2027-01-02T08:10:00.000Z" and info.summary?

      assert {[{:compacted, %{message_id: "g-1:2", trigger: :manual}}], _state} =
               tell.(Stores.completed(1, 1), 1200, state)

      # What a load replays is history.
      assert {[], _state} = tell.(Stores.completed(1, 1), 600, %{state | replay?: true})

      # Without a time no later read would know it.
      untimed = %{
        "method" => "_x.ai/session_notification",
        "params" => %{"update" => Stores.completed(1, 1)}
      }

      assert {[{:compacted, %{made_up_id?: true}}], _, _} =
               Grok.handle_line(Jason.encode!(untimed), state)
    end
  end

  describe "Antigravity" do
    @describetag spec: "ontic.harness.acp.req.compaction"

    test "each checkpoint has the sizes of the replies beside it, and its summary", %{home: home} do
      pointer = Stores.agy!(home, "a-1", [@at, DateTime.add(@at, 600)])
      assert {:ok, found} = AgyStore.compactions(pointer)
      assert sizes(found) == [{"a-1:2", nil, 512_153, 28_386}, {"a-1:5", nil, 512_153, 28_386}]
      assert {:ok, [%{message_id: "a-1:5"}]} = AgyStore.compactions(pointer, after: 2)

      assert {:ok, %{summary: "## Goal\nCount the slots.", trigger: nil, pre_tokens: 512_153}} =
               AgyStore.compaction(pointer, "a-1:2")

      for id <- ~w(a-1:1 a-1:3 a-2:2 a-1 2 a-1:../2),
          do: assert({:error, :gone} = AgyStore.compaction(pointer, id))

      assert {:ok, %{messages: messages}} = AgyStore.window(pointer, nil, nil)
      assert for(%{role: :compaction} = m <- messages, do: m.message_id) == ~w(a-1:2 a-1:5)
      refute Enum.any?(messages, &is_map_key(&1, :sent))
    end

    test "the end of a turn tells each one that came in this process, once", %{home: home} do
      old = DateTime.add(DateTime.utc_now(), -3600)
      new = DateTime.add(DateTime.utc_now(), 60)
      Stores.agy!(home, "a-1", [old])
      {_, state} = :antigravity |> launch(home) |> Antigravity.handshake()

      end_turn = fn state ->
        state = %{state | pending: %{9 => {"session/prompt", nil}}, home: home, acp_id: "a-1"}
        result = %{"jsonrpc" => "2.0", "id" => 9, "result" => %{"stopReason" => "end_turn"}}
        {events, _lines, state} = Antigravity.handle_line(Jason.encode!(result), state)
        {for({:compacted, info} <- events, do: info), state}
      end

      assert {[], state} = end_turn.(%{state | phase: :ready})
      Stores.agy!(home, "a-1", [old, new])
      assert {[info], state} = end_turn.(state)

      assert %{message_id: "a-1:5", pre_tokens: 512_153, post_tokens: 28_386, summary?: true} =
               info

      assert {[], _state} = end_turn.(state)
    end

    test "its transcript tells the same when the store is gone", %{home: home} do
      [_db, path] = [nil, hd(AgyStore.transcript_jsonl_paths(home, "a-1"))]
      File.mkdir_p!(Path.dirname(path))

      line = fn type, step, more ->
        Map.merge(
          %{
            "type" => type,
            "step_index" => step,
            "status" => "DONE",
            "created_at" => "2027-01-02T08:00:00Z"
          },
          more
        )
      end

      tokens = &%{"input_tokens" => &1, "cache_read_tokens" => &2, "output_tokens" => &3}

      lines = [
        line.("USER_INPUT", 0, %{"content" => "Count."}),
        line.(
          "PLANNER_RESPONSE",
          1,
          Map.put(tokens.(3_100, 508_876, 177), "content", "Counted.")
        ),
        line.("CHECKPOINT", 2, %{
          "content" => "# Resuming\n<summary>\n## Goal\nCount.\n</summary>\nGo on."
        }),
        line.("PLANNER_RESPONSE", 3, Map.put(tokens.(12_546, 15_840, 577), "content", "On."))
      ]

      File.write!(path, Enum.map_join(lines, "\n", &Jason.encode!/1))
      pointer = %{"home" => home, "id" => "a-1"}
      assert {:ok, found} = AgyStore.compactions(pointer)
      assert sizes(found) == [{"a-1:2", nil, 512_153, 28_386}]
      assert {:ok, %{summary: "## Goal\nCount."}} = AgyStore.compaction(pointer, "a-1:2")
    end
  end

  defp launch(harness, home) do
    %Launch{
      session_id: "0193f1c2-7a4e-7b10-9c3d-5e6f7a8b9c0d",
      harness: harness,
      executable: "/shims/program",
      argv: [],
      env: [],
      cwd: "/tmp/ontic-work",
      profile: "personal",
      profile_home: home,
      permission: :ask,
      instructions: "",
      mcpd_mounts: []
    }
  end
end
