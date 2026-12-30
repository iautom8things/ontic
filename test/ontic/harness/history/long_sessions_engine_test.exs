defmodule Ontic.Harness.History.LongSessionsEngineTest do
  # Fast long-history readers, OffsetIndex 256 KiB chunking + incremental tail
  # extension + AGY caching, Codex response_item decoding, backward call/compaction
  # lookup, AgyStore head_prompt + transcript_full.jsonl fallback, Search raw-line
  # prefilter + O(N) window_until + centered_window/window_after.
  use ExUnit.Case, async: true

  @moduletag :harness

  import Ontic.ClaudeTranscript

  alias Ontic.Harness.{ACP, Antigravity}
  alias Ontic.Harness.ACP.AgyStore
  alias Ontic.Harness.Grok.Store, as: GrokStore
  alias Ontic.Harness.History.{Claude, Codex, OffsetIndex, Search}

  @at "2026-12-18T10:00:00Z"

  setup do
    Ontic.TestEnv.mark_async()
    :ok
  end

  ## Codex response_item & hybrid rollouts

  @tag spec: "ontic.harness.codex.history_reader"
  test "Codex decodes external codex_cli_rs response_item rollouts with tools and skips injected prompts" do
    home = Ontic.TestTmp.dir!("codex-ext-resp")
    id = "ext-codex-01"
    path = Path.join([home, "sessions", "2026", "12", "18", "rollout-2026-12-18-#{id}.jsonl"])
    File.mkdir_p!(Path.dirname(path))

    lines = [
      json_line(%{
        type: "session_meta",
        timestamp: @at,
        payload: %{id: id, cwd: "/tmp/my-repo", originator: "codex_cli_rs"}
      }),
      json_line(%{
        type: "response_item",
        timestamp: @at,
        payload: %{
          type: "message",
          role: "user",
          content: [
            %{type: "input_text", text: "<environment_context>\nfoo\n</environment_context>"}
          ]
        }
      }),
      json_line(%{
        type: "response_item",
        timestamp: @at,
        payload: %{
          type: "message",
          role: "user",
          content: [%{type: "input_text", text: "# AGENTS.md instructions for /tmp/my-repo"}]
        }
      }),
      json_line(%{
        type: "response_item",
        timestamp: @at,
        payload: %{
          type: "message",
          id: "u-1",
          role: "user",
          content: [%{type: "input_text", text: "Fix the failing parser test"}]
        }
      }),
      json_line(%{
        type: "response_item",
        timestamp: @at,
        payload: %{
          type: "function_call",
          name: "exec_command",
          call_id: "call-sh-1",
          arguments: Jason.encode!(%{cmd: "mix test test/parser_test.exs"})
        }
      }),
      json_line(%{
        type: "response_item",
        timestamp: @at,
        payload: %{
          type: "function_call_output",
          call_id: "call-sh-1",
          output: Jason.encode!(%{output: "1 test, 0 failures", metadata: %{exit_code: 0}})
        }
      }),
      json_line(%{
        type: "response_item",
        timestamp: @at,
        payload: %{
          type: "custom_tool_call",
          name: "apply_patch",
          call_id: "call-patch-1",
          input: "*** Begin Patch\n*** End Patch"
        }
      }),
      json_line(%{
        type: "response_item",
        timestamp: @at,
        payload: %{
          type: "custom_tool_call_output",
          call_id: "call-patch-1",
          output: "Patched cleanly."
        }
      }),
      json_line(%{
        type: "response_item",
        timestamp: @at,
        payload: %{
          type: "message",
          id: "a-1",
          role: "assistant",
          content: [%{type: "output_text", text: "Parser test fixed and passing."}]
        }
      })
    ]

    File.write!(path, lines)
    pointer = %{"harness" => "codex", "home" => home, "id" => id, "store" => path}

    assert {:ok, messages} = Codex.read(pointer)
    assert [user, tool_msg, reply] = messages
    assert user.role == :user
    assert user.text == "Fix the failing parser test"

    assert tool_msg.role == :assistant
    assert Enum.map(tool_msg.tools, & &1.name) == ["Bash", "apply_patch"]
    [bash, patch] = tool_msg.tools
    assert bash.call_id == "call-sh-1"
    assert bash.input["command"] == "mix test test/parser_test.exs"
    assert bash.output == "1 test, 0 failures"
    assert bash.error == false
    assert patch.call_id == "call-patch-1"
    assert patch.output == "Patched cleanly."

    assert reply.role == :assistant
    assert reply.text == "Parser test fixed and passing."

    # Window & OffsetIndex recognize the response_item prompt cleanly.
    assert {:ok, %{prompts: 1, cursor: nil, messages: win_msgs}} = Codex.window(pointer, nil, nil)
    assert length(win_msgs) == 3

    assert {:ok, _size, offsets} = OffsetIndex.prompts(:codex, path)
    assert tuple_size(offsets) == 1

    # Backward call lookup resolves response_item function_call + output.
    assert %{call_id: "call-sh-1", name: "Bash", output: "1 test, 0 failures"} =
             Codex.call(pointer, "call-sh-1")

    assert %{call_id: "call-patch-1", name: "apply_patch", output: "Patched cleanly."} =
             Codex.call(pointer, "call-patch-1")
  end

  @tag spec: "ontic.harness.codex.history_reader"
  test "Codex hybrid rollout (external response_item turns followed by app-server item_completed) has zero duplicates" do
    home = Ontic.TestTmp.dir!("codex-hybrid")
    id = "hybrid-01"
    path = Path.join([home, "sessions", "2026", "12", "18", "rollout-2026-12-18-#{id}.jsonl"])
    File.mkdir_p!(Path.dirname(path))

    lines = [
      # Turn 1: pure external CLI response_item
      json_line(%{
        type: "response_item",
        timestamp: "2026-12-18T10:00:00Z",
        payload: %{
          type: "message",
          id: "ext-u1",
          role: "user",
          content: [%{type: "input_text", text: "Turn 1 external"}]
        }
      }),
      json_line(%{
        type: "response_item",
        timestamp: "2026-12-18T10:00:05Z",
        payload: %{
          type: "message",
          id: "ext-a1",
          role: "assistant",
          content: [%{type: "output_text", text: "Reply 1 external"}]
        }
      }),
      # Turn 2: resumed in Ontic app-server (both response_item AND item_completed!)
      json_line(%{
        type: "response_item",
        timestamp: "2026-12-18T10:01:00Z",
        payload: %{
          type: "message",
          id: "raw-u2",
          role: "user",
          content: [%{type: "input_text", text: "Turn 2 resumed"}]
        }
      }),
      json_line(%{
        type: "event_msg",
        timestamp: "2026-12-18T10:01:01Z",
        payload: %{
          type: "item_completed",
          turn_id: "t2",
          item: %{
            type: "UserMessage",
            id: "ev-u2",
            content: [%{type: "text", text: "Turn 2 resumed"}]
          }
        }
      }),
      json_line(%{
        type: "event_msg",
        timestamp: "2026-12-18T10:01:05Z",
        payload: %{
          type: "item_completed",
          turn_id: "t2",
          item: %{
            type: "AgentMessage",
            id: "ev-a2",
            content: [%{type: "Text", text: "Reply 2 resumed"}]
          }
        }
      })
    ]

    File.write!(path, lines)
    pointer = %{"harness" => "codex", "home" => home, "id" => id, "store" => path}

    assert {:ok, messages} = Codex.read(pointer)

    assert Enum.map(messages, &{&1.role, &1.text}) == [
             {:user, "Turn 1 external"},
             {:assistant, "Reply 1 external"},
             {:user, "Turn 2 resumed"},
             {:assistant, "Reply 2 resumed"}
           ]

    assert {:ok, %{prompts: 2, messages: win_msgs}} = Codex.window(pointer, nil, nil)
    assert Enum.map(win_msgs, & &1.text) == Enum.map(messages, & &1.text)

    # OffsetIndex counts 2 prompts and points Turn 2 at the item_completed offset.
    assert {:ok, _size, {p1, p2}} = OffsetIndex.prompts(:codex, path)
    assert {:ok, p2_line} = OffsetIndex.pread(path, elem(p2, 0), elem(p2, 1))
    assert p2_line =~ "UserMessage"
    assert {:ok, p1_line} = OffsetIndex.pread(path, elem(p1, 0), elem(p1, 1))
    assert p1_line =~ "Turn 1 external"
  end

  ## OffsetIndex 256 KB scanner + incremental tail extension + AGY caching

  @tag spec: "ontic.web.threads.req.earlier_history"
  test "OffsetIndex extends incrementally on tail appends and caches Antigravity SQLite on {db, wal}" do
    dir = Ontic.TestTmp.dir!("offset-inc")
    path = Path.join(dir, "claude-inc.jsonl")

    # Exceed one 256 KiB chunk so chunk-boundary carry logic is exercised.
    big_padding = String.duplicate("z", 12_000)

    initial_lines =
      for n <- 1..30 do
        [
          prompt("Prompt #{n}", @at, "u-#{n}"),
          said("m-#{n}", "Reply #{n} #{big_padding}", @at)
        ]
      end
      |> List.flatten()
      |> Enum.map(&(Jason.encode!(&1) <> "\n"))

    File.write!(path, initial_lines)
    assert File.stat!(path).size > 256 * 1024

    assert {:ok, size1, offsets1} = OffsetIndex.prompts(:claude, path)
    assert tuple_size(offsets1) == 30

    # Warm hit returns identical tuple.
    assert {:ok, ^size1, ^offsets1} = OffsetIndex.prompts(:claude, path)

    # Append 5 more turns -> incremental tail extension.
    appended =
      for n <- 31..35 do
        [
          prompt("Prompt #{n}", @at, "u-#{n}"),
          said("m-#{n}", "Reply #{n}", @at)
        ]
      end
      |> List.flatten()
      |> Enum.map(&(Jason.encode!(&1) <> "\n"))

    File.write!(path, appended, [:append])
    assert {:ok, size2, offsets2} = OffsetIndex.prompts(:claude, path)
    assert size2 > size1
    assert tuple_size(offsets2) == 35

    # Every pread matches exact JSON line for both old and newly appended prompts.
    for idx <- [0, 14, 29, 30, 34] do
      {off, len} = elem(offsets2, idx)
      assert {:ok, raw} = OffsetIndex.pread(path, off, len)
      assert {:ok, %{"uuid" => uuid}} = Jason.decode(raw)
      assert uuid == "u-#{idx + 1}"
    end

    # Antigravity SQLite caches on {db, wal} mtime+size and invalidates on update.
    agy_home = Ontic.TestTmp.dir!("offset-agy")

    db =
      write_agy_db!(agy_home, "agy-cache-1", [
        {:user, "First"},
        {:assistant, "Hi"},
        {:user, "Second"}
      ])

    assert {:ok, nil, {0, 2}} = OffsetIndex.prompts(:antigravity, db)
    assert {:ok, nil, {0, 2}} = OffsetIndex.prompts(:antigravity, db)

    # Insert a new prompt row and verify cache invalidates cleanly.
    payload = proto_field(19, proto_field(2, "Third"))

    {_, 0} =
      System.cmd("sqlite3", [
        db,
        "INSERT INTO steps VALUES (3, 14, 0, X'#{Base.encode16(payload)}', NULL);"
      ])

    assert {:ok, nil, {0, 2, 3}} = OffsetIndex.prompts(:antigravity, db)
  end

  ## Backward Claude.call / Claude.compaction & Grok.Store.call + 16 MB cap

  @tag spec: "ontic.web.threads.req.stored_call_lookup"
  test "Claude.call and Claude.compaction scan backward and return exact tool & compaction records" do
    records =
      [
        prompt("Turn 1", "2026-12-18T09:00:00Z", "u-1"),
        thinks_and_calls(
          "m-1",
          "thinking",
          "toolu_early",
          "Read",
          %{"file_path" => "/a"},
          "2026-12-18T09:00:01Z"
        ),
        result("toolu_early", "early output", "2026-12-18T09:00:02Z"),
        said("m-1", "Done 1", "2026-12-18T09:00:03Z"),
        %{
          "type" => "system",
          "subtype" => "compact_boundary",
          "uuid" => "cmp-1",
          "timestamp" => "2026-12-18T09:05:00Z",
          "compactMetadata" => %{"trigger" => "auto", "preTokens" => 150_000}
        },
        %{
          "type" => "user",
          "uuid" => "cmp-sum-1",
          "isCompactSummary" => true,
          "timestamp" => "2026-12-18T09:05:01Z",
          "message" => %{"role" => "user", "content" => "Summary of turn 1"}
        },
        %{
          "type" => "assistant",
          "timestamp" => "2026-12-18T09:05:05Z",
          "message" => %{
            "id" => "m-post",
            "role" => "assistant",
            "content" => [%{"type" => "text", "text" => "Resuming."}],
            "usage" => %{"input_tokens" => 12_000, "cache_read_input_tokens" => 3_000}
          }
        },
        prompt("Turn 2", "2026-12-18T09:10:00Z", "u-2"),
        thinks_and_calls(
          "m-2",
          "thinking",
          "toolu_late",
          "Bash",
          %{"command" => "ls"},
          "2026-12-18T09:10:01Z"
        ),
        result("toolu_late", "late output", "2026-12-18T09:10:02Z"),
        said("m-2", "Done 2", "2026-12-18T09:10:03Z")
      ]

    {_id, pointer} = write!(records, "claude-backward")

    assert %{call_id: "toolu_late", name: "Bash", output: "late output"} =
             Claude.call(pointer, "toolu_late")

    assert %{call_id: "toolu_early", name: "Read", output: "early output"} =
             Claude.call(pointer, "toolu_early")

    assert Claude.call(pointer, "toolu_missing") == nil

    assert {:ok,
            %{
              trigger: :auto,
              pre_tokens: 150_000,
              post_tokens: 15_000,
              summary: "Summary of turn 1"
            }} = Claude.compaction(pointer, "cmp-1")

    assert {:error, :gone} = Claude.compaction(pointer, "cmp-missing")
  end

  @tag spec: "ontic.web.threads.req.stored_call_lookup"
  test "Grok.Store.call scans backward across multi-update tool calls and caps window at 16 MB" do
    home = Ontic.TestTmp.dir!("grok-backward")
    id = "grok-call-1"
    path = GrokStore.path(home, "/tmp/proj", id)
    File.mkdir_p!(Path.dirname(path))

    lines = [
      grok_line("user_message_chunk", %{
        "content" => %{"text" => "Turn 1"},
        "_meta" => %{"promptIndex" => 0}
      }),
      grok_line("tool_call", %{
        "toolCallId" => "gc-1",
        "status" => "in_progress",
        "_meta" => %{"x.ai/tool" => %{"name" => "Bash"}},
        "rawInput" => %{"command" => "echo old"}
      }),
      grok_line("tool_call_update", %{
        "toolCallId" => "gc-1",
        "status" => "completed",
        "rawOutput" => %{"output" => "old"}
      }),
      grok_line("user_message_chunk", %{
        "content" => %{"text" => "Turn 2"},
        "_meta" => %{"promptIndex" => 1}
      }),
      grok_line("tool_call", %{
        "toolCallId" => "gc-2",
        "status" => "in_progress",
        "_meta" => %{"x.ai/tool" => %{"name" => "Bash"}},
        "rawInput" => %{"command" => "echo new"}
      }),
      grok_line("tool_call_update", %{
        "toolCallId" => "gc-2",
        "status" => "completed",
        "rawOutput" => %{"output" => "new-result"}
      })
    ]

    File.write!(path, lines)
    pointer = %{"harness" => "grok", "home" => home, "id" => id, "store" => path}

    assert %{
             call_id: "gc-2",
             name: "Bash",
             input: %{"command" => "echo new"},
             output: "new-result"
           } =
             GrokStore.call(pointer, "gc-2")

    assert %{call_id: "gc-1", name: "Bash", input: %{"command" => "echo old"}, output: "old"} =
             GrokStore.call(pointer, "gc-1")

    assert GrokStore.call(pointer, "gc-missing") == nil
  end

  ## AgyStore head_prompt & transcript_full.jsonl fallback

  @tag spec: "ontic.harness.acp.req.history_from_store"
  test "AgyStore.head_prompt reads prompt #1 minimally and falls back to transcript_full.jsonl when .db is missing" do
    home = Ontic.TestTmp.dir!("agy-head")
    id = "agy-conv-1"

    write_agy_db!(home, id, [
      {:user, "Original goal prompt"},
      {:assistant, "Ack"},
      {:user, "Turn 2"}
    ])

    pointer = %{"harness" => "antigravity", "home" => home, "id" => id}

    assert {:ok, "Original goal prompt"} = AgyStore.head_prompt(pointer)

    # Missing .db falls back seamlessly to brain/<id>/transcript_full.jsonl.
    id2 = "agy-jsonl-only"
    jsonl = Path.join([home, "antigravity-cli", "brain", id2, "transcript_full.jsonl"])
    File.mkdir_p!(Path.dirname(jsonl))

    File.write!(jsonl, [
      json_line(%{
        type: "USER_INPUT",
        step_index: 1,
        source: "SYSTEM_SDK",
        content: "ignored sdk",
        created_at: @at
      }),
      json_line(%{
        type: "USER_INPUT",
        step_index: 2,
        content: "First real AGY prompt\n<ADDITIONAL_METADATA>meta</ADDITIONAL_METADATA>",
        created_at: @at
      }),
      json_line(%{
        type: "PLANNER_RESPONSE",
        step_index: 3,
        content: "Checking the logs.",
        tool_calls: [%{id: "tc-1", name: "run_command", args: %{"CommandLine" => "ls"}}],
        created_at: @at
      }),
      json_line(%{
        type: "GENERIC",
        step_index: 4,
        tool_call_id: "tc-1",
        content: "file_a.ex",
        created_at: @at
      })
    ])

    pointer2 = %{"harness" => "antigravity", "home" => home, "id" => id2}
    assert {:ok, ^jsonl} = AgyStore.locate(pointer2)
    assert {:ok, "First real AGY prompt"} = AgyStore.head_prompt(pointer2)
    assert {:ok, [user, reply]} = AgyStore.read(pointer2)
    assert user.text == "First real AGY prompt"
    assert reply.text == "Checking the logs."
    assert [%{call_id: "tc-1", name: "Bash", output: "file_a.ex"}] = reply.tools
    assert %{call_id: "tc-1", output: "file_a.ex"} = AgyStore.call(pointer2, "tc-1")
    assert {:ok, %{prompts: 1, cursor: nil}} = AgyStore.window(pointer2, nil, nil)
  end

  @tag spec: "ontic.harness.acp.req.history_from_store"
  test "a reply agy stopped is no reply, and one from before a compaction is" do
    home = Ontic.TestTmp.dir!("agy-stopped")
    pointer = %{"harness" => "antigravity", "home" => home, "id" => "agy-stopped-1"}

    write_agy_db!(home, "agy-stopped-1", [
      {:user, "Is the export done?"},
      {:reply, 5, "It started at nine."},
      {:reply, 7, "First try"},
      {:reply, 6, ""},
      {:call, "call-1"},
      {:reply, 3, "It is done."}
    ])

    said = ["Is the export done?", "It started at nine.", "", "It is done."]

    for read <- [&AgyStore.read/1, &AgyStore.read_range(&1, 0, nil)] do
      assert {:ok, messages} = read.(pointer)
      assert Enum.map(messages, & &1.text) == said
      # The stopped try's own call stays on the page, and joins no other reply.
      assert [_, %{tools: []}, %{tools: [%{call_id: "call-1"}]}, %{tools: []}] = messages
    end

    assert {:ok, %{messages: page}} = AgyStore.window(pointer, nil, nil)
    assert Enum.map(page, & &1.text) == said

    assert {:ok, found} = AgyStore.search_prose(pointer)

    assert Enum.map(found, & &1.text) ==
             ["It is done.", "It started at nine.", "Is the export done?"]

    jsonl =
      Path.join([home, "antigravity-cli", "brain", "agy-stopped-2", "transcript_full.jsonl"])

    File.mkdir_p!(Path.dirname(jsonl))

    File.write!(
      jsonl,
      for {status, text} <- [{"ERROR", "First try"}, {"CANCELED", ""}, {"DONE", "Done."}] do
        json_line(%{type: "PLANNER_RESPONSE", status: status, content: text, created_at: @at})
      end
    )

    assert {:ok, [%{text: "Done."}]} = AgyStore.read(%{pointer | "id" => "agy-stopped-2"})
  end

  # Made by hand: no real row with status 6 and text has been seen.
  @tag spec: "ontic.harness.acp.req.history_from_store"
  test "a reply stopped halfway keeps its text, marked, and is no answer" do
    home = Ontic.TestTmp.dir!("agy-halfway")
    pointer = %{"harness" => "antigravity", "home" => home, "id" => "agy-halfway-1"}

    write_agy_db!(home, "agy-halfway-1", [
      {:user, "Is the export done?"},
      {:reply, 3, "It is done."},
      {:user, "List the rows."},
      {:reply, 6, "The first rows are"}
    ])

    jsonl =
      Path.join([home, "antigravity-cli", "brain", "agy-halfway-2", "transcript_full.jsonl"])

    File.mkdir_p!(Path.dirname(jsonl))

    File.write!(jsonl, [
      json_line(%{type: "USER_INPUT", content: "List the rows.", created_at: @at}),
      json_line(%{
        type: "PLANNER_RESPONSE",
        status: "CANCELED",
        content: "The first rows are",
        created_at: @at
      })
    ])

    for id <- ["agy-halfway-1", "agy-halfway-2"] do
      assert {:ok, messages} = AgyStore.read(%{pointer | "id" => id})
      assert %{text: "The first rows are", stopped: true} = List.last(messages)
      assert Enum.count(messages, & &1[:stopped]) == 1

      assert [%{type: :agent, text: "The first rows are"}, %{type: :system, text: line}] =
               messages |> OnticWeb.ThreadLive.Entries.stored() |> Enum.take(-2)

      assert line == "This reply was stopped halfway."
    end

    assert {:ok, found} = AgyStore.search_prose(pointer)
    assert hd(found).text == "The first rows are"

    # The live page keeps it too: only a try agy stopped itself leaves.
    refute AgyStore.stopped_reply?(pointer, "The first rows are")
  end

  @tag spec: "ontic.harness.acp.req.history_from_store"
  test "a live try agy stopped leaves the page when the next one starts" do
    home = Ontic.TestTmp.dir!("agy-live-stopped")

    write_agy_db!(home, "s-1", [
      {:user, "Is the export done?"},
      {:reply, 3, "Looking."},
      {:reply, 7, "First try\n"},
      {:reply, 2, "It is"}
    ])

    state =
      struct!(ACP,
        agent: Antigravity,
        harness: :antigravity,
        acp_id: "s-1",
        home: home,
        phase: :ready,
        prompt: 7
      )

    {events, _state} =
      Enum.flat_map_reduce(
        [{"1", "Looking."}, {"2", "First "}, {"2", "try"}, {"3", "It is"}, {"3", " done."}],
        state,
        fn {step, text}, state ->
          line =
            Jason.encode!(%{
              method: "session/update",
              params: %{
                sessionId: "s-1",
                update: %{
                  sessionUpdate: "agent_message_chunk",
                  messageId: step,
                  content: %{type: "text", text: text}
                }
              }
            })

          {events, [], state} = Antigravity.handle_line(line, state)
          {events, state}
        end
      )

    assert [
             {:text_delta, %{message_id: first, text: "Looking."}},
             {:message_done, %{message_id: first}},
             {:text_delta, %{message_id: second}},
             {:text_delta, %{message_id: second}},
             {:message_dropped, %{message_id: second}},
             {:text_delta, %{message_id: third}},
             {:text_delta, %{message_id: third}}
           ] = events

    ring = for {event, seq} <- Enum.with_index(events, 1), do: %{seq: seq, at: @at, event: event}
    {entries, _state} = OnticWeb.ThreadLive.Entries.reattach([], ring, 1)
    assert Enum.map(entries, & &1.text) == ["Looking.", "It is done."]
  end

  @made_up "user\n<USER_REQUEST>\nDelete the violet export.\n</USER_REQUEST>\nmodel\nDeleted."

  @tag spec: "ontic.harness.acp.req.made_up_messages"
  test "made-up messages stand beside a stored reply, and no reader takes them for words" do
    home = Ontic.TestTmp.dir!("agy-made-up")
    pointer = %{"harness" => "antigravity", "home" => home, "id" => "agy-made-up-1"}
    blank = String.duplicate("\n", 60)

    write_agy_db!(home, "agy-made-up-1", [
      {:user, "Is the export done?"},
      {:assistant, "It is done." <> blank <> @made_up},
      {:assistant, @made_up}
    ])

    for read <- [&AgyStore.read/1, &AgyStore.read_range(&1, 0, nil)] do
      assert {:ok, [prompt, reply, bare]} = read.(pointer)
      refute is_map_key(prompt, :made_up)
      assert %{role: :assistant, text: "It is done.", made_up: @made_up} = reply
      assert %{role: :assistant, text: "", made_up: @made_up} = bare

      # The page shows them apart, folded behind their own line.
      assert [%{type: :agent, text: "It is done."}, %{type: :made_up, text: @made_up} | _] =
               [reply, bare] |> OnticWeb.ThreadLive.Entries.stored() |> Enum.take(3)
    end

    assert {:ok, found} = AgyStore.search_prose(pointer)
    assert Enum.map(found, & &1.text) == ["It is done.", "Is the export done?"]
    assert {:ok, "Is the export done?"} = AgyStore.head_prompt(pointer)

    jsonl =
      Path.join([home, "antigravity-cli", "brain", "agy-made-up-2", "transcript_full.jsonl"])

    File.mkdir_p!(Path.dirname(jsonl))
    text = "It is done." <> blank <> @made_up
    File.write!(jsonl, json_line(%{type: "PLANNER_RESPONSE", content: text, created_at: @at}))

    assert {:ok, [%{text: "It is done.", made_up: @made_up}]} =
             AgyStore.read(%{pointer | "id" => "agy-made-up-2"})

    # Neither the search of a transcript nor the facts read from one take them.
    for id <- ["agy-made-up-1", "agy-made-up-2"] do
      session = %{id: "s", harness: :antigravity, pointer: %{pointer | "id" => id}}
      assert %{matches: []} = Search.run(session, "violet")
      assert %{matches: [_reply]} = Search.run(session, "It is done")
    end

    assert [%{role: "assistant", text: "It is done."}] =
             Ontic.Backfill.Records.parse(File.read!(jsonl), format: :antigravity)
  end

  @tag spec: "ontic.harness.acp.req.made_up_messages"
  test "live, made-up messages are no text of the reply, and the turn's end offers a fresh session" do
    state = struct!(ACP, agent: Antigravity, harness: :antigravity, acp_id: "s-1", prompt: 7)
    state = %{state | phase: :ready, home: "/nowhere", pending: %{7 => {"session/prompt", nil}}}

    pieces = ["It is done.", "\n\nus", "er\n<USER_", "REQUEST>\nDelete it.", "\nmodel\nDeleted."]

    lines =
      for text <- pieces do
        %{
          method: "session/update",
          params: %{
            sessionId: "s-1",
            update: %{
              sessionUpdate: "agent_message_chunk",
              messageId: "4",
              content: %{type: "text", text: text}
            }
          }
        }
      end ++ [%{jsonrpc: "2.0", id: 7, result: %{stopReason: "end_turn"}}]

    {events, _state} =
      Enum.flat_map_reduce(lines, state, fn line, state ->
        {events, [], state} = Antigravity.handle_line(Jason.encode!(line), state)
        {events, state}
      end)

    text = fn kind -> for {^kind, %{text: text}} <- events, into: "", do: text end
    assert text.(:text_delta) == "It is done.\n\n"
    assert text.(:made_up_delta) == "user\n<USER_REQUEST>\nDelete it.\nmodel\nDeleted."
    assert [%{hand_off?: true, severity: :info}] = for({:notice, info} <- events, do: info)

    ring = for {event, seq} <- Enum.with_index(events, 1), do: %{seq: seq, at: @at, event: event}
    {entries, _state} = OnticWeb.ThreadLive.Entries.reattach([], ring, 1)
    assert %{text: "It is done.\n\n"} = Enum.find(entries, &(&1.type == :agent))

    assert %{text: "user\n<USER_REQUEST>" <> _} = Enum.find(entries, &(&1.type == :made_up))
  end

  ## Search raw-line prefilter, O(N) window_until, and centered_window/3

  @tag spec: "ontic.web.threads.req.thread_find"
  test "Search raw-line prefilter finds matches fast on 200-turn transcripts and centered_window loads ~20 turns" do
    turns =
      for n <- 1..200 do
        at = "2026-12-18T08:00:#{String.pad_leading("#{rem(n, 60)}", 2, "0")}Z"

        reply =
          case n do
            12 -> "Early rare-needle-token near ~/.ssh/id_rsa"
            105 -> "Middle rare-needle-token in turn 105"
            _ -> "Routine reply #{n} " <> String.duplicate("padding ", 120)
          end

        [
          prompt("Prompt #{n}", at, "u-#{n}"),
          thinks_and_calls("m-#{n}", "rare-needle-token in thinking", "t-#{n}", "Read", %{}, at),
          result("t-#{n}", "rare-needle-token in tool output", at),
          said("m-#{n}", reply, at)
        ]
      end

    {hsid, pointer} = write!(List.flatten(turns), "search-200")
    session = %{id: "s-200", harness: :claude, harness_session_id: hsid, pointer: pointer}

    # Fast prefiltered search finds ONLY prose hits (ignores thinking & tool output) and hides secret paths.
    result = Search.run(session, "rare-needle-token")
    assert result.more? == false
    assert [mid, early] = result.matches
    assert mid.prompt_index == 200 - 105 + 1
    assert mid.entry_dom_id == "entry-msg-m-105"
    assert early.prompt_index == 200 - 12 + 1
    assert early.snippet =~ "[hidden]"
    refute early.snippet =~ "id_rsa"

    # Miss returns empty quickly without decoding every turn.
    assert %{matches: [], more?: false} = Search.run(session, "definitely-not-present-xyz")

    # centered_window/3 loads a bounded ~21-turn window around turn 105 (radius 10)
    # without loading turns 1..94 or 116..200.
    centered = Search.centered_window(session, {:turn, 105}, radius: 10)
    assert centered.prompts == 21
    assert centered.before == 94
    assert centered.after == 85
    assert centered.total_prompts == 200
    assert centered.has_newer? == true
    assert is_integer(centered.cursor)
    assert is_integer(centered.newer_cursor)

    user_texts = for m <- centered.messages, m.role == :user, do: m.text
    assert hd(user_texts) == "Prompt 95"
    assert List.last(user_texts) == "Prompt 115"

    # Stepping forward via window_after/3 advances cleanly toward the live tail.
    newer = Search.window_after(session, centered.newer_cursor, count: 10)
    assert newer.prompts == 10
    newer_users = for m <- newer.messages, m.role == :user, do: m.text
    assert hd(newer_users) == "Prompt 116"
    assert List.last(newer_users) == "Prompt 125"
    assert newer.has_newer? == true

    # centered_window on a Search match near turn 12 reaches start cleanly.
    early_win = Search.centered_window(session, early, radius: 10)
    assert early_win.has_newer? == true
    assert Enum.any?(early_win.messages, &(&1.message_id == "m-12"))

    # O(N) window_until preserves exact message order and prompt count.
    win_fn = fn cursor ->
      {:ok, page} = Claude.window(pointer, cursor, nil)
      page
    end

    until_page = Search.window_until(win_fn, &(&1.prompts >= 25))
    assert until_page.prompts == 30
    until_users = for m <- until_page.messages, m.role == :user, do: m.text
    assert hd(until_users) == "Prompt 171"
    assert List.last(until_users) == "Prompt 200"
  end

  @tag spec: "ontic.web.threads.req.thread_find"
  test "Search fast path and centered_window work for Antigravity SQLite and Grok stores" do
    # Antigravity SQLite
    agy_home = Ontic.TestTmp.dir!("search-agy")

    entries =
      for n <- 1..25 do
        reply = if n == 4, do: "Found agy-special-needle here", else: "Answer #{n}"
        [{:user, "Question #{n}"}, {:assistant, reply}]
      end
      |> List.flatten()

    write_agy_db!(agy_home, "agy-search-1", entries)

    agy_session = %{
      id: "s-agy",
      harness: :antigravity,
      pointer: %{"harness" => "antigravity", "home" => agy_home, "id" => "agy-search-1"}
    }

    assert %{matches: [hit], more?: false} = Search.run(agy_session, "agy-special-needle")
    assert hit.prompt_index == 25 - 4 + 1
    assert hit.snippet =~ "agy-special-needle"

    centered = Search.centered_window(agy_session, {:turn, 12}, radius: 3)
    assert centered.prompts == 7
    assert centered.before == 8
    assert centered.after == 10
    assert centered.has_newer? == true
    assert Enum.any?(centered.messages, &(&1.text == "Question 12"))

    # Grok updates.jsonl (with split assistant chunks!)
    grok_home = Ontic.TestTmp.dir!("search-grok")
    grok_id = "grok-search-1"
    grok_path = GrokStore.path(grok_home, "/tmp/g", grok_id)
    File.mkdir_p!(Path.dirname(grok_path))

    grok_lines =
      for n <- 1..15 do
        chunks =
          if n == 3 do
            [
              grok_line("agent_message_chunk", %{
                "content" => %{"text" => "Split grok-"},
                "_meta" => %{"promptId" => "p#{n}", "streamStartMs" => n}
              }),
              grok_line("agent_message_chunk", %{
                "content" => %{"text" => "needle-phrase works"},
                "_meta" => %{"promptId" => "p#{n}", "streamStartMs" => n}
              })
            ]
          else
            [
              grok_line("agent_message_chunk", %{
                "content" => %{"text" => "Normal reply #{n}"},
                "_meta" => %{"promptId" => "p#{n}", "streamStartMs" => n}
              })
            ]
          end

        [
          grok_line("user_message_chunk", %{
            "content" => %{"text" => "Grok prompt #{n}"},
            "_meta" => %{"promptIndex" => n - 1}
          })
          | chunks
        ]
      end
      |> List.flatten()

    File.write!(grok_path, grok_lines)

    grok_session = %{
      id: "s-grok",
      harness: :grok,
      pointer: %{"harness" => "grok", "home" => grok_home, "id" => grok_id, "store" => grok_path}
    }

    assert %{matches: [grok_hit], more?: false} = Search.run(grok_session, "grok-needle-phrase")
    assert grok_hit.prompt_index == 15 - 3 + 1
    assert grok_hit.snippet =~ "grok-needle-phrase"
  end

  ## Helpers

  defp json_line(map), do: Jason.encode!(map) <> "\n"

  defp grok_line(variant, update) do
    meta = Map.get(update, "_meta", %{})

    Jason.encode!(%{
      "timestamp" => 1_796_464_800,
      "method" => "session/update",
      "params" => %{
        "_meta" => meta,
        "update" => Map.put(update, "sessionUpdate", variant)
      }
    }) <> "\n"
  end

  defp write_agy_db!(home, id, entries) do
    file = AgyStore.path(home, id)
    File.mkdir_p!(Path.dirname(file))

    schema = """
    PRAGMA journal_mode = WAL;
    CREATE TABLE steps (
      idx INTEGER PRIMARY KEY, step_type INTEGER, status INTEGER, step_payload BLOB, error_details BLOB
    );
    """

    inserts =
      for {entry, idx} <- Enum.with_index(entries) do
        {type, status, payload} =
          case entry do
            {:user, text} -> {14, 3, proto_field(19, proto_field(2, text))}
            {:assistant, text} -> {15, 3, proto_field(20, proto_field(1, text))}
            {:reply, status, text} -> {15, status, proto_field(20, proto_field(1, text))}
            {:call, id} -> {132, 6, proto_field(5, proto_field(4, proto_field(1, id)))}
          end

        "INSERT INTO steps VALUES (#{idx}, #{type}, #{status}, X'#{Base.encode16(payload)}', NULL);\n"
      end

    sql_file = file <> ".sql"
    File.write!(sql_file, [schema | inserts])
    {_, 0} = System.cmd("sqlite3", [file, ".read '#{sql_file}'"])
    File.rm!(sql_file)
    file
  end

  # Minimal protobuf length-delimited field encoder (wire type 2) matching Protobuf.decode/1.
  defp proto_field(field_num, data) when is_binary(data) do
    tag = Bitwise.bsl(field_num, 3) |> Bitwise.bor(2)
    encode_varint(tag) <> encode_varint(byte_size(data)) <> data
  end

  defp encode_varint(n) when n < 128, do: <<n>>

  defp encode_varint(n) do
    <<Bitwise.bor(Bitwise.band(n, 0x7F), 0x80)>> <> encode_varint(Bitwise.bsr(n, 7))
  end
end
