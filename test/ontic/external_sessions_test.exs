defmodule Ontic.ExternalSessionsTest do
  # First-class external CLI session discovery, manual path/ID inspection,
  # zero-copy idempotent attach, native takeover priming, harness/profile
  # preservation, and context_exhausted session rotation.
  use Ontic.RuntimeCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :runtime
  @moduletag spec: "ontic.runtime.session.req.restart"

  alias Ontic.{
    Agents,
    ExternalSessions,
    FakeHarness,
    Ontology,
    PrWatcher,
    Repo,
    Runtime,
    Threads,
    Tools,
    ToolsHelpers
  }

  alias Ontic.Context.Checkpoint
  alias Ontic.ExternalSessions.Attach
  alias Ontic.Harness.Grok.Store, as: GrokStore
  alias Ontic.Harness.History.Claude
  alias Ontic.Jobs.SessionDistill
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread
  alias Ontic.Watches.Watch

  @at "2026-12-18T11:00:00Z"

  test "ExternalSessions.discover finds Claude, Codex response_item, Antigravity, and Grok without git remote and flags live? without hiding" do
    base = Ontic.TestTmp.dir!("ext-disc")
    claude_home = Path.join(base, "claude")
    codex_home = Path.join(base, "codex")
    agy_home = Path.join(base, "agy")
    grok_home = Path.join(base, "grok")
    local_cwd = Path.join(base, "unregistered-local-dir")
    File.mkdir_p!(local_cwd)

    # 1. Claude session (just modified -> live?: true, NOT hidden!)
    claude_id = "claude-ext-101"

    claude_path =
      Path.join([claude_home, "projects", Claude.project_dir(local_cwd), "#{claude_id}.jsonl"])

    File.mkdir_p!(Path.dirname(claude_path))

    File.write!(claude_path, [
      Jason.encode!(%{
        type: "user",
        uuid: "cu-1",
        sessionId: claude_id,
        cwd: local_cwd,
        timestamp: @at,
        message: %{role: "user", content: "Refactor the cache layer cleanly"}
      }) <> "\n",
      Jason.encode!(%{
        type: "assistant",
        timestamp: @at,
        message: %{id: "ca-1", role: "assistant", content: [%{type: "text", text: "On it."}]}
      }) <> "\n"
    ])

    # 2. Codex external CLI response_item session
    codex_id = "codex-ext-202"

    codex_path =
      Path.join([
        codex_home,
        "sessions",
        "2026",
        "12",
        "18",
        "rollout-2026-12-18-#{codex_id}.jsonl"
      ])

    File.mkdir_p!(Path.dirname(codex_path))

    File.write!(codex_path, [
      Jason.encode!(%{
        type: "session_meta",
        timestamp: @at,
        payload: %{id: codex_id, cwd: local_cwd, originator: "codex_cli_rs"}
      }) <> "\n",
      Jason.encode!(%{
        type: "response_item",
        timestamp: @at,
        payload: %{
          type: "message",
          role: "user",
          content: [%{type: "input_text", text: "Debug the Codex worker"}]
        }
      }) <> "\n"
    ])

    # 3. Antigravity brain transcript_full.jsonl session
    agy_id = "agy-ext-303"
    agy_jsonl = Path.join([agy_home, "antigravity-cli", "brain", agy_id, "transcript_full.jsonl"])
    File.mkdir_p!(Path.dirname(agy_jsonl))

    File.write!(
      agy_jsonl,
      Jason.encode!(%{
        type: "USER_INPUT",
        step_index: 1,
        content: "Review migration plan",
        created_at: @at
      }) <>
        "\n"
    )

    # 4. Grok updates.jsonl session
    grok_id = "grok-ext-404"
    grok_path = GrokStore.path(grok_home, local_cwd, grok_id)
    File.mkdir_p!(Path.dirname(grok_path))

    File.write!(
      grok_path,
      Jason.encode!(%{
        timestamp: 1_796_464_800,
        method: "session/update",
        params: %{
          "_meta" => %{"promptIndex" => 0},
          "update" => %{
            "sessionUpdate" => "user_message_chunk",
            "content" => %{"text" => "Summarize telemetry"}
          }
        }
      }) <> "\n"
    )

    roots = %{
      claude: [%{name: "work", home: claude_home, domain: :work}],
      codex: [%{name: "work", home: codex_home, domain: :work}],
      antigravity: [%{name: "personal", home: agy_home, domain: :personal}],
      grok: [%{name: "personal", home: grok_home, domain: :personal}]
    }

    assert {:ok, entries} = ExternalSessions.discover(roots: roots)
    by_id = Map.new(entries, &{&1.session_id, &1})

    assert %{
             harness: :claude,
             cwd: ^local_cwd,
             first_prompt: "Refactor the cache layer cleanly",
             turn_count: 1,
             live?: true,
             already_imported_thread_slug: nil
           } = by_id[claude_id]

    assert %{
             harness: :codex,
             cwd: ^local_cwd,
             first_prompt: "Debug the Codex worker",
             turn_count: 1
           } = by_id[codex_id]

    assert %{harness: :antigravity, first_prompt: "Review migration plan", turn_count: 1} =
             by_id[agy_id]

    assert %{harness: :grok, cwd: ^local_cwd, first_prompt: "Summarize telemetry", turn_count: 1} =
             by_id[grok_id]

    # Query filter narrows cleanly.
    assert {:ok, [only_codex]} = ExternalSessions.discover(roots: roots, query: "Codex worker")
    assert only_codex.session_id == codex_id

    # Manual lookup by session ID finds across roots.
    assert {:ok, found_by_id} = ExternalSessions.find_manual(codex_id, roots: roots)
    assert found_by_id.path == codex_path

    # Manual lookup by standalone file path outside any profile home works & rejects forbidden paths.
    standalone = Path.join(base, "standalone-copy.jsonl")
    File.cp!(codex_path, standalone)
    assert {:ok, manual_entry} = ExternalSessions.inspect_source(standalone, roots: roots)
    assert manual_entry.harness == :codex
    assert manual_entry.path == standalone
    assert manual_entry.resumable? == false

    assert {:error, :forbidden_path} =
             ExternalSessions.inspect_source("/Users/test/.config/ontic/secrets.jsonl")

    assert {:error, :forbidden_path} =
             ExternalSessions.inspect_source("/Users/test/.config/mcpd/admin.jsonl")
  end

  test "ExternalSessions.Attach is zero-copy, idempotent, preserves Codex override inside Claude-PM project, and supports locate external_path fallback",
       %{seeded: s} do
    base = Ontic.TestTmp.dir!("ext-attach")
    codex_home = Path.join(base, "codex-home")
    repo_dir = Path.join(base, "external-repo")
    File.mkdir_p!(repo_dir)

    codex_id = "codex-attach-01"

    codex_path =
      Path.join([
        codex_home,
        "sessions",
        "2026",
        "12",
        "18",
        "rollout-2026-12-18-#{codex_id}.jsonl"
      ])

    File.mkdir_p!(Path.dirname(codex_path))

    File.write!(codex_path, [
      Jason.encode!(%{
        type: "session_meta",
        timestamp: @at,
        payload: %{id: codex_id, cwd: repo_dir, originator: "codex_cli_rs"}
      }) <> "\n",
      Jason.encode!(%{
        type: "response_item",
        timestamp: @at,
        payload: %{
          type: "message",
          role: "user",
          content: [%{type: "input_text", text: "Investigate queue latency"}]
        }
      }) <> "\n",
      Jason.encode!(%{
        type: "response_item",
        timestamp: @at,
        payload: %{
          type: "message",
          role: "assistant",
          content: [%{type: "output_text", text: "Queue latency is caused by lock contention."}]
        }
      }) <> "\n"
    ])

    roots = %{codex: [%{name: "work", home: codex_home, domain: :work}]}
    {:ok, entry} = ExternalSessions.inspect_source(codex_path, roots: roots)

    # Triage PM runs Claude by default; attaching a Codex session in :native mode
    # must preserve {:codex, "work"} on both Thread and Session.
    assert Agents.current_version(s.pm).harness == :claude

    assert {:ok, %{thread: thread, session: session, created?: true}} =
             Attach.attach_detailed(entry, project_id: s.triage.id, mode: :native)

    assert %Thread{harness: :codex, profile: "work", project_id: project_id} = thread
    assert project_id == s.triage.id
    assert session.source == "external"
    assert session.context_primed_at == nil
    assert session.external_path == codex_path
    assert session.status == :ended
    assert session.end_reason == :idle
    assert session.harness == :codex
    assert session.profile == "work"
    assert session.harness_session_id == codex_id
    assert session.cwd == repo_dir

    # Idempotent attach returns the exact same thread (by {harness, id} AND by path).
    assert {:ok, same_thread} = Attach.attach(entry, project_id: s.triage.id)
    assert same_thread.id == thread.id

    assert {:ok, %{thread: same_again, created?: false}} =
             Attach.attach_detailed(codex_path, roots: roots, project_id: s.triage.id)

    assert same_again.id == thread.id

    # Discovery now reports already_imported_thread_slug!
    assert {:ok, [discovered]} = ExternalSessions.discover(roots: roots)
    assert discovered.already_imported_thread_id == thread.id
    assert discovered.already_imported_thread_slug == thread.id

    # Standalone file outside any profile home is readable via external_path fallback.
    standalone = Path.join(base, "standalone-claude.jsonl")

    File.write!(standalone, [
      Jason.encode!(%{
        type: "user",
        uuid: "su-1",
        timestamp: @at,
        message: %{role: "user", content: "Standalone prompt"}
      }) <> "\n",
      Jason.encode!(%{
        type: "assistant",
        timestamp: @at,
        message: %{
          id: "sa-1",
          role: "assistant",
          content: [%{type: "text", text: "Standalone reply"}]
        }
      }) <> "\n"
    ])

    {:ok, standalone_entry} = ExternalSessions.inspect_source(standalone, roots: %{})

    assert {:ok, %{thread: st_thread, session: st_session}} =
             Attach.attach_detailed(standalone_entry, project_id: s.triage.id, profile: "work")

    assert st_session.external_path == standalone
    assert {:ok, ^standalone} = Claude.locate(st_session.pointer)
    assert {:ok, ^standalone} = Claude.locate(st_session)

    assert {:ok, [%{text: "Standalone prompt"}, %{text: "Standalone reply"}]} =
             Claude.read(st_session.pointer)

    assert st_thread.project_id == s.triage.id
  end

  test "Runtime injects one-time :takeover <ontic-context> on first native resume of external session, stamps context_primed_at, and preserves harness/profile",
       %{seeded: s, log: log} do
    # Seed a standing project fact so we verify project facts enter the takeover block.
    {:ok, node} =
      Ontology.create_node(:owner, %{
        kind: :note,
        name: "Takeover runbook",
        project_id: s.triage.id
      })

    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "note",
        value: "External takeover verified fact",
        project_id: s.triage.id
      })

    # Write a real Codex rollout under a temp home and attach natively into Claude-PM project.
    base = Ontic.TestTmp.dir!("ext-resume")
    codex_home = Path.join(base, "codex-work")
    repo_dir = Path.join(base, "my-repo")
    File.mkdir_p!(repo_dir)
    ext_id = "ext-takeover-1"

    rollout =
      Path.join([
        codex_home,
        "sessions",
        "2026",
        "12",
        "18",
        "rollout-2026-12-18-#{ext_id}.jsonl"
      ])

    File.mkdir_p!(Path.dirname(rollout))

    File.write!(rollout, [
      Jason.encode!(%{
        type: "session_meta",
        timestamp: @at,
        payload: %{id: ext_id, cwd: repo_dir, originator: "codex_cli_rs"}
      }) <> "\n",
      Jason.encode!(%{
        type: "response_item",
        timestamp: @at,
        payload: %{
          type: "message",
          role: "user",
          content: [%{type: "input_text", text: "Started in CLI"}]
        }
      }) <> "\n"
    ])

    roots = %{codex: [%{name: "work", home: codex_home, domain: :work}]}
    {:ok, entry} = ExternalSessions.inspect_source(rollout, roots: roots)

    # FakeHarness marks sessions resumable cleanly; attach natively into Claude-PM project.
    {:ok, %{thread: thread, session: attached}} =
      Attach.attach_detailed(entry, project_id: s.triage.id, mode: :native)

    assert attached.source == "external"
    assert attached.context_primed_at == nil

    # Start the thread via Runtime: must natively resume Codex (NOT handoff to Claude!)
    # and inject one-time :takeover <ontic-context> on prompt #1.
    sid = start!(s.pm, thread_id: thread.id)
    resumed_row = Repo.get!(Session, sid)
    assert resumed_row.harness == :codex
    assert resumed_row.profile == "work"
    assert resumed_row.parent_session_id == attached.id
    assert resumed_row.handoff_from_id == nil
    assert resumed_row.source == "external"
    assert resumed_row.cwd == repo_dir

    say!(sid, "m-1", "Continue from CLI")
    await_event(sid, {:turn_done, _})

    [first_prompt] = FakeHarness.prompts(log)
    assert first_prompt["session"] == sid
    assert first_prompt["text"] =~ "<ontic-context>"
    assert first_prompt["text"] =~ "## Ontic session takeover"
    assert first_prompt["text"] =~ "External takeover verified fact"
    assert first_prompt["text"] =~ fact.ref
    assert first_prompt["text"] =~ "MCP servers available"
    assert first_prompt["text"] =~ "Continue from CLI"

    # Both attached and resumed rows now have context_primed_at stamped!
    assert Repo.reload!(attached).context_primed_at != nil
    assert Repo.reload!(resumed_row).context_primed_at != nil

    # Second prompt in same session must NOT repeat takeover block.
    say!(sid, "m-2", "Second follow-up")
    await_event(sid, {:turn_done, _})

    prompts_after_2 = FakeHarness.prompts(log)
    second_prompt = List.last(prompts_after_2)
    refute second_prompt["text"] =~ "## Ontic session takeover"

    # Ending as :idle and resuming again must NOT re-inject takeover block!
    :ok = Runtime.end_session(sid, :idle)
    await_status(sid, :ended)

    sid2 = start!(s.pm, thread_id: thread.id)
    say!(sid2, "m-3", "Third follow-up after idle")
    await_event(sid2, {:turn_done, _})

    third_prompt = FakeHarness.prompts(log) |> List.last()
    assert third_prompt["session"] == sid2
    refute third_prompt["text"] =~ "## Ontic session takeover"
  end

  test "Runtime.rotate_session supports trigger: :context_exhausted cleanly, preserving watches and carrying queued prompts",
       %{seeded: s, log: log} do
    now = DateTime.utc_now()
    {:ok, thread} = Threads.create(s.triage, %{title: "Exhausted rotate"}, by: :owner)
    sid = start!(s.pm, thread_id: thread.id)
    session = Repo.get!(Session, sid)

    {:ok, %{watch: %{id: watch_id}}} =
      Tools.call(ToolsHelpers.ctx(session), "watches.create", %{
        "label" => "CI watch",
        "interval_seconds" => 120
      })

    pr_watch =
      Repo.insert!(%PrWatcher.Watch{
        repo_slug: "northwind/ontic-work",
        pr_number: 99,
        domain: :work,
        target_kind: :thread,
        target_ref: thread.id,
        status: :active,
        expires_at: DateTime.add(now, 86_400, :second)
      })

    # Hold turn busy and queue a prompt in inbox before rotating.
    :ok = Runtime.send_system(sid, "!hang", "test")
    await_event(sid, {:turn_started, _})

    {:ok, _} =
      Inbox.put(sid, %{
        message_id: "queued-before-exhaust",
        by: :owner,
        text: "Carry this prompt past context exhaustion"
      })

    assert {:ok, %{ended_session_id: ^sid, checkpoint: cp, next_session_id: next_id}} =
             Runtime.rotate_session(sid, trigger: :context_exhausted, prewarm: true)

    assert is_binary(next_id) and next_id != sid
    assert %Checkpoint{trigger: :pre_compact} = cp
    assert cp.carried_stats["rotation_trigger"] == "context_exhausted"

    # Watches and PR watches remain active.
    assert Repo.get!(Watch, watch_id).status == :active
    assert Repo.get!(PrWatcher.Watch, pr_watch.id).status == :active

    # Queued prompt is delivered to the replacement session.
    assert eventually(fn ->
             Enum.any?(
               FakeHarness.prompts(log),
               &(&1["session"] == next_id and
                   &1["text"] =~ "Carry this prompt past context exhaustion")
             )
           end)

    # Enqueued SessionDistill runs cleanly without invalid_trigger errors.
    assert [job] = all_enqueued(worker: SessionDistill)
    assert :ok = SessionDistill.perform(%Oban.Job{args: job.args})
  end
end
