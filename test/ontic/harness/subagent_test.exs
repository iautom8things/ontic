defmodule Ontic.Harness.SubagentTest do
  # One subagent's transcript, read through Ontic.Harness.Subagent.read/3
  # and each harness's subagent_history/3 from files laid out as Claude,
  # Codex and agy keep them under a tmp home: the id checked before any
  # path is built, the file kept inside its directory by real path, the
  # read bounded to its newest part, and nothing written anywhere.
  use ExUnit.Case, async: true

  @moduletag :harness

  alias Ontic.Harness.ACP.AgyStore
  alias Ontic.Harness.History.Claude, as: ClaudeHistory
  alias Ontic.Harness.Subagent

  @at "2026-12-09T12:00:00.000Z"

  defp line(record), do: [Jason.encode!(record), "\n"]

  defp claude_session! do
    home = Ontic.TestTmp.dir!("subagent-claude")
    id = Ecto.UUID.generate()
    file = Path.join([home, "projects", ClaudeHistory.project_dir("/tmp/sub2"), id <> ".jsonl"])
    File.mkdir_p!(Path.join(Path.rootname(file), "subagents"))
    {%{harness: :claude, pointer: %{"home" => home, "id" => id}}, file}
  end

  defp sidechain(record), do: Map.merge(%{isSidechain: true, timestamp: @at}, record)

  defp claude_agent_lines do
    [
      sidechain(%{type: "user", uuid: "u1", message: %{content: "Read the sources and report."}}),
      sidechain(%{
        type: "assistant",
        message: %{
          id: "a1",
          content: [
            %{type: "text", text: "Reading them now."},
            %{type: "tool_use", id: "t1", name: "Bash", input: %{command: "ls lib"}}
          ]
        }
      }),
      sidechain(%{
        type: "user",
        uuid: "u2",
        message: %{
          content: [
            %{type: "tool_result", tool_use_id: "t1", content: String.duplicate("x", 5_000)}
          ]
        }
      }),
      sidechain(%{
        type: "assistant",
        message: %{id: "a2", content: [%{type: "text", text: "Three sources read."}]}
      })
    ]
  end

  @tag spec: "ontic.harness.claude.req.subagent_transcript"
  @tag spec: "ontic.web.threads.req.subagent_evidence"
  test "a Claude subagent reads from its own sidechain file, its output clipped, while the parent keeps subagent evidence and skips sidechains" do
    {session, file} = claude_session!()

    File.write!(file, [
      line(%{type: "user", uuid: "p1", timestamp: @at, message: %{content: "Explore it"}}),
      line(%{
        type: "assistant",
        timestamp: @at,
        message: %{
          id: "a-agent",
          content: [
            %{
              type: "tool_use",
              id: "toolu_agent",
              name: "Agent",
              input: %{description: "Count the tests", subagent_type: "Explore"}
            }
          ]
        }
      }),
      line(%{
        type: "user",
        uuid: "r-agent",
        timestamp: @at,
        message: %{
          content: [%{type: "tool_result", tool_use_id: "toolu_agent", content: "Done."}]
        },
        toolUseResult: %{
          status: "completed",
          agentId: "aee770b8445b9b2b7",
          totalTokens: 19_031,
          totalToolUseCount: 1,
          totalDurationMs: 3_271
        }
      }),
      line(sidechain(%{type: "user", uuid: "leak", message: %{content: "Not the parent's."}}))
    ])

    path = Path.join([Path.rootname(file), "subagents", "agent-aee770b8445b9b2b7.jsonl"])
    File.write!(path, Enum.map(claude_agent_lines(), &line/1))

    assert {:ok, %{messages: messages, truncated?: false}} =
             Subagent.read(session, "aee770b8445b9b2b7")

    assert [
             %{role: :user, text: "Read the sources and report."},
             %{role: :assistant, text: "Reading them now.", tools: [tool]},
             %{role: :assistant, text: "Three sources read."}
           ] = messages

    assert tool.name == "Bash"
    assert byte_size(tool.output) < 2_100
    assert String.ends_with?(tool.output, "…")

    assert {:ok, [%{role: :user, text: "Explore it"}, %{role: :assistant, tools: [agent_call]}]} =
             ClaudeHistory.read(session.pointer)

    assert agent_call.subagent_meta == %{
             agent_id: "aee770b8445b9b2b7",
             status: :completed,
             tokens: 19_031,
             tool_uses: 1,
             duration_ms: 3_271
           }

    # Bad ids and symlinks escaping the subagents directory are refused.
    for bad <- ["../agent-x", "a/b", "..", "", " a", "a\0b", "a\\b", String.duplicate("a", 129)] do
      assert {:error, {:bad_pointer, _}} = Subagent.read(session, bad), inspect(bad)
    end

    assert Subagent.read(session, "not-yet") == {:error, :gone}

    outside = Path.join(Ontic.TestTmp.dir!("subagent-outside"), "secret.jsonl")
    File.write!(outside, Enum.map(claude_agent_lines(), &line/1))
    link = Path.join([Path.rootname(file), "subagents", "agent-evil.jsonl"])
    File.ln_s!(outside, link)
    assert Subagent.read(session, "evil") == {:error, :gone}
  end

  @tag spec: "ontic.harness.claude.req.workflow_agents"
  test "a workflow's agent reads from its run's folder, and an ended workflow from what Claude wrote down" do
    {session, file} = claude_session!()
    root = Path.rootname(file)
    File.write!(file, "")
    run = Path.join(root, "subagents/workflows/wf_1")
    File.mkdir_p!(run)
    File.write!(Path.join(run, "agent-a1.jsonl"), Enum.map(claude_agent_lines(), &line/1))
    assert {:ok, %{messages: [_ | _]}} = Subagent.read(session, "a1")

    File.mkdir_p!(Path.join(root, "workflows"))

    File.write!(
      Path.join(root, "workflows/wf_1.json"),
      Jason.encode!(%{
        taskId: "w1",
        workflowProgress: [
          %{type: "workflow_phase", index: 1, title: "Collect"},
          %{type: "workflow_agent", index: 1, label: "count", state: "done", resultPreview: "a"}
        ]
      })
    )

    assert {:ok, %{workflow: %{phases: ["Collect"], agents: [%{answer: "a"}]}}} =
             Subagent.read(session, "w1")

    assert Subagent.read(session, "w2") == {:error, :gone}
  end

  @tag spec: "ontic.harness.claude.req.job_output"
  test "a background command's output reads its end from Claude's own file, and never one a link leads to" do
    {session, file} = claude_session!()
    File.write!(file, "")
    tmp = Ontic.TestTmp.dir!("claude-output")

    dir =
      Path.join([
        tmp,
        "claude-#{File.stat!(file).uid}",
        ClaudeHistory.project_dir("/tmp/sub2"),
        Path.basename(file, ".jsonl"),
        "tasks"
      ])

    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "b1.output"), "tick 1\ntick 2\n")
    assert Subagent.output(session, "b1", tmp: tmp) == {:ok, {"tick 1\ntick 2\n", false}}

    File.write!(Path.join(dir, "b2.output"), String.duplicate("a line of text\n", 10_000))
    assert {:ok, {text, true}} = Subagent.output(session, "b2", tmp: tmp)
    assert byte_size(text) <= 64 * 1024

    File.ln_s!(file, Path.join(dir, "b3.output"))
    assert Subagent.output(session, "b3", tmp: tmp) == {:error, :gone}
    assert Subagent.output(session, "none", tmp: tmp) == {:error, :gone}
    assert {:error, {:bad_pointer, _}} = Subagent.output(session, "../b1", tmp: tmp)
  end

  @tag spec: "ontic.harness.codex.req.subagent_transcript"
  test "a Codex subagent reads from its own rollout under sessions, named for its thread" do
    home = Ontic.TestTmp.dir!("subagent-codex")
    thread = "019b0c3e-child-thread"

    path =
      Path.join([
        home,
        "sessions",
        "2026",
        "12",
        "09",
        "rollout-2026-12-09T12-00-00-#{thread}.jsonl"
      ])

    File.mkdir_p!(Path.dirname(path))

    item = fn item ->
      line(%{
        timestamp: @at,
        type: "event_msg",
        payload: %{type: "item_completed", turn_id: "t1", item: item}
      })
    end

    File.write!(path, [
      item.(%{type: "UserMessage", id: "u1", content: [%{type: "text", text: "Run pwd."}]}),
      item.(%{
        type: "CommandExecution",
        id: "c1",
        command: ["/bin/zsh", "-lc", "pwd"],
        aggregated_output: "/tmp/sub2\n",
        exit_code: 0,
        status: "completed"
      }),
      item.(%{
        type: "AgentMessage",
        id: "m1",
        content: [%{type: "text", text: "It is /tmp/sub2."}]
      })
    ])

    session = %{harness: :codex, pointer: %{"home" => home, "id" => "parent-thread"}}

    assert {:ok, %{messages: messages, truncated?: false}} = Subagent.read(session, thread)

    assert [
             %{role: :user, text: "Run pwd."},
             %{role: :assistant, text: "", tools: [%{name: "Bash", output: "/tmp/sub2\n"}]},
             %{role: :assistant, text: "It is /tmp/sub2."}
           ] = messages

    assert Subagent.read(session, "no-such-thread") == {:error, :gone}
  end

  @tag spec: "ontic.harness.acp.req.subagent_projection"
  test "an Antigravity subagent reads its own conversation from agy's store, and Grok keeps none on its own" do
    home = Ontic.TestTmp.dir!("subagent-agy")
    id = Ecto.UUID.generate()
    path = AgyStore.path(home, id)
    File.mkdir_p!(Path.dirname(path))

    [prompt, reply | _] =
      "test/fixtures/acp/agy_store_steps.jsonl"
      |> File.stream!()
      |> Enum.take(2)
      |> Enum.map(&Jason.decode!/1)

    sql = """
    CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, status INTEGER,
                        step_payload BLOB, error_details BLOB);
    INSERT INTO steps VALUES (0, 14, 3, X'#{prompt["step_payload"]}', NULL),
                             (1, 15, 3, X'#{reply["step_payload"]}', NULL);
    """

    assert {"", 0} = System.cmd("sqlite3", [path, sql])

    agy = %{harness: :antigravity, pointer: %{"home" => home, "id" => Ecto.UUID.generate()}}
    assert {:ok, %{messages: [%{role: :user}, %{role: :assistant}]}} = Subagent.read(agy, id)
    assert Subagent.read(agy, Ecto.UUID.generate()) == {:error, :gone}

    grok = %{harness: :grok, pointer: %{"home" => home, "id" => "g-1"}}
    assert Subagent.read(grok, "anything") == {:error, :unsupported}

    agy_meta = %{"Role" => "Echo Runner", "TypeName" => "self"}

    assert Subagent.identity(%{}, agy_meta, "Run invoke_subagent") ==
             %{name: "Echo Runner", agent_type: "self"}

    assert Subagent.identity(%{}, Map.put(agy_meta, "role", "Memory"), nil) ==
             %{name: "Memory", agent_type: "self"}
  end
end
