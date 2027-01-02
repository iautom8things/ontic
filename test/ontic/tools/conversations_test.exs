defmodule Ontic.Tools.ConversationsTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :tools

  import Ontic.ToolsHelpers

  alias Ontic.Harness.ACP.AgyStore
  alias Ontic.Harness.Grok.Store, as: GrokStore
  alias Ontic.Harness.History.Claude, as: History
  alias Ontic.Projects
  alias Ontic.Repo
  alias Ontic.Threads.Thread
  alias Ontic.Tools

  setup :clean_secrets

  setup do
    %{seeded: seed!(), home: Path.join(Ontic.TestTmp.dir!("conversations"), "claude-home")}
  end

  defp jsonl!(home, id, texts) do
    path = Path.join([home, "projects", History.project_dir("/tmp/ontic-work"), id <> ".jsonl"])
    File.mkdir_p!(Path.dirname(path))

    lines =
      for text <- texts do
        Jason.encode!(%{
          "type" => "assistant",
          "uuid" => Ecto.UUID.generate(),
          "message" => %{
            "id" => "msg_" <> Ecto.UUID.generate(),
            "role" => "assistant",
            "content" => [%{"type" => "text", "text" => text}]
          }
        })
      end

    File.write!(path, Enum.map_join(lines, "", &(&1 <> "\n")))
    path
  end

  defp past!(agent, home, id, pointer \\ %{}) do
    session!(agent, %{
      status: :ended,
      harness_session_id: id,
      pointer: Map.merge(%{"harness" => "claude", "home" => home, "id" => id}, pointer)
    })
  end

  defp read(caller, past),
    do: Tools.call(ctx(caller), "conversations.read", %{"session" => past.id})

  @tag spec: "ontic.tools.conversations_read"
  @tag spec: "ontic.tools.scn.claude_session_read"
  @tag spec: "ontic.visibility.transcripts_as_stored"
  test "conversations.read answers the session's own file as stored, and no other",
       %{seeded: s, home: home} do
    id = Ecto.UUID.generate()
    path = jsonl!(home, id, ["deploy key FAKE-TOKEN-1234 is set"])
    jsonl!(home, Ecto.UUID.generate(), ["OTHER-SESSION text"])

    assert {:ok, result} = read(session!(s.pm), past!(s.pm, home, id, %{"store" => path}))

    assert [%{role: "assistant", text: "deploy key FAKE-TOKEN-1234 is set"}] = result.messages
    refute Jason.encode!(result) =~ "OTHER-SESSION"
  end

  @tag spec: ["ontic.tools.conversations_read", "ontic.house.req.only_typed_words"]
  test "a user message names its writer when the owner did not type it, and loaded skills stay out",
       %{seeded: s} do
    import Ontic.ClaudeTranscript

    at = "2026-12-09T06:41:00Z"

    peer =
      "[Ontic: Scout, session 01a2b6f2-929c-7ba3-a0e3-db0435268843, sent this with messages.send. Not from Owner.]"

    skill = Map.put(prompt("Base directory for this skill: /skills/review", at), "isMeta", true)
    summary = Map.put(prompt("This session is being continued", at), "isCompactSummary", true)

    records = [
      prompt("[Ontic: recovery]\n\nOntic restarted.", at),
      prompt("Paint the pier", at),
      skill,
      summary,
      prompt("#{peer}\n\nUse blue", at),
      prompt("/review the pier", at),
      result("t-1", "blue", at)
    ]

    {id, pointer} = write!(records, "conversations-who")
    attrs = %{status: :ended, harness_session_id: id, pointer: pointer}
    past = session!(s.pm, attrs)
    who = fn -> read(session!(s.pm), past) |> elem(1) |> Map.fetch!(:messages) end

    assert ["system", nil, "agent", nil, "tool"] = Enum.map(who.(), & &1[:from])
    refute inspect(who.()) =~ "skills/review"

    # Some commands go out without a sender's line, so once an agent sent one, nobody knows whose this is.
    command = %{session_id: past.id, by: :peer, message_id: "command-peer:#{past.id}:m-1"}
    Repo.insert!(struct!(Ontic.Runtime.Inbox.Row, command))
    assert ["system", nil, "agent", "unknown", "tool"] = Enum.map(who.(), & &1[:from])

    # A program that writes in the owner's place leaves every such text in doubt.
    program = %{session_id: past.id, by: :owner, message_id: "m-2"}

    Repo.insert!(
      struct!(Ontic.Runtime.Inbox.Row, Map.put(program, :attachments, %{"starter" => "x"}))
    )

    assert ["system", "unknown", "agent", "unknown", "tool"] = Enum.map(who.(), & &1[:from])
  end

  @tag spec: "ontic.tools.conversations_read"
  @tag spec: "ontic.tools.scn.other_session_file_refused"
  @tag spec: "ontic.visibility.scn.reads_stay_in_scope"
  @tag spec: "ontic.harness.claude.req.history_pointer_home"
  test "a pointer whose store names another session's file reads only its own",
       %{seeded: s, home: home} do
    id = Ecto.UUID.generate()
    other = jsonl!(home, Ecto.UUID.generate(), ["OTHER-SESSION text"])

    past = past!(s.pm, home, id, %{"store" => other})
    assert {:error, why} = read(session!(s.pm), past)
    assert why =~ "no longer has"

    jsonl!(home, id, ["its own text"])
    assert {:ok, %{messages: [%{text: "its own text"}]}} = read(session!(s.pm), past)
  end

  @tag spec: "ontic.tools.conversations_read"
  @tag spec: "ontic.tools.scn.bad_pointer_refused"
  @tag spec: "ontic.tools.scn.no_reader_for_harness"
  test "bad pointers and harnesses with no reader return clear errors", %{seeded: s} do
    caller = session!(s.pm)
    bad_home = past!(s.pm, "projects/claude-home", Ecto.UUID.generate())
    assert {:error, why} = read(caller, bad_home)
    assert why =~ "projects/claude-home is not an absolute path"

    unknown_harness =
      session!(s.pm, %{
        status: :ended,
        pointer: %{"harness" => "future", "id" => "session-1"}
      })

    assert {:error, no_reader} = read(caller, unknown_harness)
    assert no_reader =~ "no reader for future"
  end

  @tag spec: "ontic.tools.conversations_read"
  @tag spec: "ontic.web.threads.req.bounded_conversation_output"
  test "a newest message over the budget comes back cut to fit, not dropped",
       %{seeded: s, home: home} do
    long = String.duplicate("日本語", 7_000)
    id = Ecto.UUID.generate()
    jsonl!(home, id, ["an earlier message", long])

    assert {:ok, %{messages: [%{text: text, cut: true}], earlier_left_out: 1} = result} =
             read(session!(s.pm), past!(s.pm, home, id))

    assert byte_size(Jason.encode!(result)) in 39_800..40_000
    assert String.valid?(text) and String.starts_with?(long, text)
  end

  @tag spec: "ontic.web.threads.req.bounded_conversation_output"
  test "codex counts short files and reports omitted bytes when a large read stops", %{
    seeded: s,
    home: home
  } do
    id = Ecto.UUID.generate()
    newest = String.duplicate("x", 42_000)
    path = write_codex_history!(home, id, ["first", "second", newest])
    caller = session!(s.pm)

    past =
      session!(s.pm, %{
        status: :ended,
        harness: :codex,
        harness_session_id: id,
        pointer: %{"harness" => "codex", "home" => home, "id" => id, "store" => path}
      })

    assert {:ok, %{messages: [clipped], earlier_left_out: 2} = exact} = read(caller, past)
    assert clipped.cut
    refute Map.has_key?(exact, :truncated)

    write_codex_history!(home, id, [String.duplicate("a", 4 * 1024 * 1024), newest])
    omitted = File.stat!(path).size - byte_size(codex_line(newest))

    assert {:ok, %{messages: [^clipped], truncated: true, omitted_bytes: ^omitted} = large} =
             read(caller, past)

    assert byte_size(Jason.encode!(large)) in 39_800..40_000
    refute Map.has_key?(large, :earlier_left_out)
  end

  @tag spec: "ontic.tools.conversations_read"
  @tag spec: "ontic.tools.scn.pointer_session_read"
  test "antigravity and grok read stored text and flatten tool-only turns across pages", %{
    seeded: s
  } do
    caller = session!(s.pm)

    for harness <- [:antigravity, :grok] do
      past = stored_session!(s.pm, harness)
      older = for i <- 1..11, do: {:user, "prompt #{i}"}
      write_store!(past, older ++ [{:assistant, "a reply"}, {:user, "next"}, {:tool, "lookup"}])

      expected_harness = to_string(harness)

      assert {:ok, %{messages: messages, earlier_left_out: 0, harness: ^expected_harness}} =
               read(caller, past)

      assert messages ==
               Enum.map(older, fn {:user, text} -> %{role: "user", text: text} end) ++
                 [
                   %{role: "assistant", text: "a reply"},
                   %{role: "user", text: "next"},
                   %{role: "assistant", text: "[called lookup]"}
                 ]
    end
  end

  @tag spec: "ontic.tools.conversations_read"
  test "a reply stopped halfway says so to the agent that reads it", %{seeded: s} do
    past = stored_session!(s.pm, :antigravity)
    write_store!(past, [{:user, "List the rows."}, {:halfway, "The first rows are"}])

    assert {:ok, %{messages: [_prompt, %{text: text}]}} = read(session!(s.pm), past)
    assert text == "The first rows are\n[stopped halfway]"
  end

  @tag spec: "ontic.tools.conversations_read"
  @tag spec: "ontic.tools.scn.work_reads_personal_refused"
  test "a work session asking for a personal session is refused with no text across harnesses",
       %{seeded: s, home: home} do
    id = Ecto.UUID.generate()
    jsonl!(home, id, ["PERSONAL-ONLY"])
    claude_past = past!(s.chief, home, id)
    pm = session!(s.pm)
    chief = session!(s.chief)

    assert {:error, why} = read(pm, claude_past)
    assert why =~ "personal"
    refute why =~ "PERSONAL-ONLY"
    assert {:ok, _} = read(chief, claude_past)

    grok_past = stored_session!(s.chief, :grok)
    write_store!(grok_past, [{:user, "personal message"}])
    assert {:error, refusal} = read(pm, grok_past)
    assert refusal =~ "reads only work"
    assert {:ok, %{messages: [%{text: "personal message"}]}} = read(chief, grok_past)
  end

  @tag spec: "ontic.tools.conversations_read"
  @tag spec: "ontic.tools.scn.own_project_read_on_any_login"
  test "a work session reads its own project's sessions on any login, and no other project's",
       %{seeded: s, home: home} do
    for domain <- [:work, :personal] do
      own = project!(domain)
      other = project!(:personal)
      caller = session!(s.pm, %{project_id: own.id})

      thread =
        Repo.insert!(%Thread{
          agent_id: s.pm.id,
          project_id: own.id,
          title: "Mine",
          harness: :claude,
          model: "opus",
          profile: "personal",
          permission: :ask
        })

      [mine, theirs] =
        for {project, thread_id} <- [{own, thread.id}, {other, nil}] do
          id = Ecto.UUID.generate()
          jsonl!(home, id, ["PERSONAL-LOGIN"])

          past!(s.pm, home, id)
          |> Ecto.Changeset.change(
            domain: :personal,
            project_id: project.id,
            thread_id: thread_id
          )
          |> Repo.update!()
        end

      assert {:ok, %{messages: [%{text: "PERSONAL-LOGIN"}]}} = read(caller, mine)
      assert {:error, refusal} = read(caller, theirs)
      refute refusal =~ "PERSONAL-LOGIN"

      thread |> Ecto.Changeset.change(project_id: other.id) |> Repo.update!()
      assert {:error, ^refusal} = read(caller, mine)
    end
  end

  defp project!(domain) do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{name: "Project #{u}", slug: "project-#{u}", domain: domain})

    project
  end

  defp write_codex_history!(home, id, texts) do
    path = Path.join(home, "sessions/rollout-test-#{id}.jsonl")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Enum.map(texts, &codex_line/1))
    path
  end

  defp codex_line(text) do
    Jason.encode!(%{
      type: "event_msg",
      payload: %{
        type: "item_completed",
        item: %{type: "AgentMessage", id: "message", content: text}
      }
    }) <> "\n"
  end

  defp stored_session!(agent, harness) do
    home = Ontic.TestTmp.dir!(to_string(harness))
    id = Ecto.UUID.generate()

    file =
      case harness do
        :antigravity -> AgyStore.path(home, id)
        :grok -> GrokStore.path(home, "/tmp", id)
      end

    session!(agent, %{
      status: :ended,
      harness: harness,
      harness_session_id: id,
      pointer: %{"harness" => to_string(harness), "home" => home, "id" => id, "store" => file}
    })
  end

  defp write_store!(past, entries) do
    file = past.pointer["store"]
    File.mkdir_p!(Path.dirname(file))

    case past.harness do
      :antigravity -> write_sqlite!(file, entries)
      :grok -> File.write!(file, Enum.map(entries, &[Jason.encode!(grok_update(&1)), "\n"]))
    end
  end

  defp write_sqlite!(file, entries) do
    schema = """
    CREATE TABLE steps (
      idx INTEGER PRIMARY KEY, step_type INTEGER, status INTEGER, step_payload BLOB, error_details BLOB
    );
    """

    inserts =
      for {entry, index} <- Enum.with_index(entries) do
        {type, payload} = agy_step(entry)
        status = if match?({:halfway, _}, entry), do: 6, else: 0

        "INSERT INTO steps VALUES (#{index}, #{type}, #{status}, X'#{Base.encode16(payload)}', NULL);\n"
      end

    File.write!(file <> ".sql", [schema | inserts])
    {_, 0} = System.cmd("sqlite3", [file, ".read '#{file}.sql'"])
  end

  defp agy_step({:user, text}), do: {14, proto_field(19, proto_field(2, text))}
  defp agy_step({:halfway, text}), do: agy_step({:assistant, text})
  defp agy_step({:assistant, text}), do: {15, proto_field(20, proto_field(1, text))}

  defp agy_step({:tool, name}) do
    args = Jason.encode!(%{query: String.duplicate("argument", 6_000)})
    call = proto_field(1, "call") <> proto_field(2, name) <> proto_field(3, args)
    {132, proto_field(5, proto_field(4, call))}
  end

  defp proto_field(number, value), do: varint(number * 8 + 2) <> varint(byte_size(value)) <> value
  defp varint(value) when value < 128, do: <<value>>
  defp varint(value), do: <<rem(value, 128) + 128>> <> varint(div(value, 128))

  defp grok_update({:tool, name}) do
    %{
      params: %{
        update: %{
          sessionUpdate: "tool_call",
          toolCallId: "call",
          rawInput: %{query: String.duplicate("argument", 6_000)},
          _meta: %{"x.ai/tool": %{name: name}}
        }
      }
    }
  end

  defp grok_update({role, text}) do
    variant = if role == :user, do: "user_message_chunk", else: "agent_message_chunk"
    %{params: %{update: %{sessionUpdate: variant, content: %{text: text}}}}
  end
end
