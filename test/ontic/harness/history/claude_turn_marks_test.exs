defmodule Ontic.Harness.History.ClaudeTurnMarksTest do
  # What a reloaded Claude session reads besides prompts and replies: the
  # wake record background work leaves, the compaction boundary and its
  # summary, and the model each subagent ran on.
  use ExUnit.Case, async: true

  @moduletag :harness

  alias Ontic.Harness.History.Claude
  alias OnticWeb.ThreadLive.Entries

  @at "2026-12-10T14:02:00.000Z"

  defp line(record), do: [Jason.encode!(record), "\n"]

  defp prompt(uuid, text),
    do: line(%{type: "user", uuid: uuid, timestamp: @at, message: %{content: text}})

  defp reply(id, text, extra \\ %{}) do
    line(%{
      type: "assistant",
      uuid: "u-" <> id,
      timestamp: @at,
      message: Map.merge(%{id: id, content: [%{type: "text", text: text}]}, extra)
    })
  end

  @wake """
  <task-notification>
  <task-id>aee770b8445b9b2b7</task-id>
  <status>completed</status>
  <summary>Agent "Sleep 60 then say hi" completed</summary>
  </task-notification>
  """

  defp session!(name, lines) do
    home = Ontic.TestTmp.dir!(name)
    path = Path.join(home, "projects/cwd/session.jsonl")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, lines)
    {%{"id" => "session", "home" => home, "store" => path}, path}
  end

  @tag spec: "ontic.harness.claude.req.wake_quiet"
  @tag spec: "ontic.web.threads.req.wake_quiet"
  @tag spec: "ontic.harness.claude.req.subagent_model"
  test "a wake record starts its turn with no bubble, in the session and the page, and a subagent's read drops it" do
    {pointer, path} =
      session!("claude-wake", [
        prompt("p1", "Run the sleeper in the background."),
        reply("a1", "Started it."),
        prompt("w1", @wake),
        reply("a2", "The sleeper said hi."),
        prompt("p2", "Mention <task-notification> in a sentence.")
      ])

    assert {:ok, messages} = Claude.read(pointer)

    assert [
             %{role: :user, text: "Run the sleeper in the background."},
             %{role: :assistant},
             %{role: :user, text: "", wake: ~s(Agent "Sleep 60 then say hi" completed)},
             %{role: :assistant},
             %{role: :user, text: "Mention <task-notification> in a sentence."} = mention
           ] = messages

    refute Map.has_key?(mention, :wake)

    # The window counts the wake as a turn, as the session numbered it.
    assert {:ok, %{prompts: 3}} = Claude.window(pointer, nil, nil)

    # The page draws two bubbles and three turns: the wake's opens quietly.
    entries = Entries.stored(Enum.take(messages, 4))
    assert [_one] = for(%{type: :you} = e <- entries, do: e)
    refute Enum.any?(entries, &(inspect(&1) =~ "task-notification"))

    agent_file = Path.join(Path.rootname(path), "subagents/agent-aee770b8445b9b2b7.jsonl")
    File.mkdir_p!(Path.dirname(agent_file))

    File.write!(agent_file, [
      line(%{
        type: "user",
        uuid: "s1",
        isSidechain: true,
        timestamp: @at,
        message: %{content: "Sleep"}
      }),
      line(%{
        type: "user",
        uuid: "s2",
        isSidechain: true,
        timestamp: @at,
        message: %{content: @wake}
      }),
      line(%{
        type: "assistant",
        isSidechain: true,
        timestamp: @at,
        message: %{id: "s3", model: "claude-haiku-5-5", content: [%{type: "text", text: "hi"}]}
      })
    ])

    assert {:ok, %{messages: transcript, model: "claude-haiku-5-5"}} =
             Claude.subagent(pointer, "aee770b8445b9b2b7")

    assert [%{role: :user, text: "Sleep"}, %{role: :assistant}] = transcript
  end

  @tag spec: "ontic.harness.claude.req.compaction"
  @tag spec: "ontic.web.threads.req.compact_divider"
  test "a compaction reads as one divider with its tokens before and after, and its summary loads on demand" do
    {pointer, _path} =
      session!("claude-compact", [
        prompt("p1", "Keep going."),
        reply("a1", "Working."),
        line(%{
          type: "system",
          subtype: "compact_boundary",
          uuid: "cb-1",
          timestamp: @at,
          compactMetadata: %{trigger: "auto", preTokens: 182_400}
        }),
        line(%{
          type: "user",
          uuid: "cs-1",
          isCompactSummary: true,
          timestamp: @at,
          message: %{content: "## Summary\n\nOwner asked for the importer."}
        }),
        reply("a2", "Picking up the importer.", %{
          usage: %{
            input_tokens: 4,
            cache_read_input_tokens: 20_000,
            cache_creation_input_tokens: 3_996
          }
        })
      ])

    assert {:ok, messages} = Claude.read(pointer)

    assert [
             %{role: :user},
             %{role: :assistant},
             %{
               role: :compaction,
               message_id: "cb-1",
               trigger: :auto,
               pre_tokens: 182_400,
               post_tokens: 24_000,
               summary?: true
             },
             %{role: :assistant, message_id: "a2"}
           ] = messages

    refute Enum.any?(messages, &(&1[:text] =~ "Owner asked for the importer"))

    assert [%{type: :compact, compact_id: "cb-1", summary?: true, post_tokens: 24_000}] =
             for(%{type: :compact} = e <- Entries.stored(messages), do: e)

    assert {:ok,
            %{
              trigger: :auto,
              pre_tokens: 182_400,
              post_tokens: 24_000,
              at: @at,
              summary: "## Summary" <> _
            }} = Claude.compaction(pointer, "cb-1")

    assert {:error, :gone} = Claude.compaction(pointer, "cb-missing")
  end

  @tag spec: "ontic.harness.claude.req.next_step"
  @tag spec: "ontic.web.threads.req.queued_mid_turn"
  test "a message read during a turn stays in that turn and is no prompt of its own" do
    {pointer, _path} =
      session!("claude-mid-turn", [
        prompt("p1", "Run the suite."),
        reply("a1", "Running."),
        line(%{
          type: "attachment",
          uuid: "x1",
          timestamp: @at,
          attachment: %{
            type: "queued_command",
            prompt: "Also check Jira",
            source_uuid: "m1",
            commandMode: "prompt",
            timestamp: @at
          }
        }),
        reply("a2", "Jira is clean."),
        prompt("p2", "Thanks.")
      ])

    assert {:ok, messages} = Claude.read(pointer)

    assert ["Run the suite.", "Running.", "Also check Jira", "Jira is clean.", "Thanks."] =
             Enum.map(messages, & &1.text)

    assert [%{mid_turn: true, text: "Also check Jira"}] = Enum.filter(messages, & &1[:mid_turn])

    assert [%{read_at: nil}, %{read_at: read_at}, %{read_at: nil}] =
             for(%{type: :you} = e <- Entries.stored(messages), do: Map.put_new(e, :read_at, nil))

    assert read_at
  end

  @tag spec: "ontic.harness.claude.req.history_message_ids"
  test "the line Claude Code writes for itself after a cut off turn is left out" do
    {pointer, _path} =
      session!("claude-no-response", [
        prompt("p1", "Run the suite."),
        reply("s1", "No response requested.", %{model: "<synthetic>"}),
        prompt("p2", "Are you there?"),
        reply("a1", "No response requested.", %{model: "claude-opus-5-6"})
      ])

    assert {:ok, messages} = Claude.read(pointer)

    assert [
             %{role: :user, text: "Run the suite."},
             %{role: :user, text: "Are you there?"},
             %{role: :assistant, message_id: "a1", text: "No response requested."}
           ] = messages
  end

  @tag spec: "ontic.harness.claude.req.history_message_ids"
  test "an error Claude Code writes under the same model still shows" do
    {pointer, _path} =
      session!("claude-synthetic-error", [
        prompt("p1", "Run the suite."),
        reply("s1", "API Error: Overloaded", %{model: "<synthetic>"})
      ])

    assert {:ok, [%{role: :user}, %{role: :assistant, text: "API Error: Overloaded"}]} =
             Claude.read(pointer)
  end
end
