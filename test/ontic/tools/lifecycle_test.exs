defmodule Ontic.Tools.LifecycleTest do
  use Ontic.RuntimeCase, async: true

  @moduletag :tools
  @behaviour Ontic.Secrets

  @impl Ontic.Secrets
  def screen(text, _opts) do
    send(self(), {:screened, text, Ontic.Repo.in_transaction?()})
    :clean
  end

  import Ontic.ToolsHelpers, only: [ctx: 1, session!: 2]
  alias Ontic.{Agents, Domains, Helpers, Repo, Runtime, Threads, Tools}
  alias Ontic.Tools.Tokens
  alias Ontic.Ledger.Change
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Runtime.SideChat
  alias Ontic.Sessions.{Session, Turn}

  defp caller(s), do: ctx(session!(s.pm, %{profile: "work"}))

  defp audited(ctx, change_id, reason) do
    change = Repo.get!(Change, change_id)
    assert change.reason == reason
    assert {change.actor_kind, change.actor_id, change.session_id, change.turn_seq} == ctx.actor
  end

  @tag spec: "ontic.tools.thread_lifecycle"
  test "the PM renames, settles and archives a local thread and reverses both states", %{
    seeded: s
  } do
    ctx = caller(s)
    {:ok, thread} = Threads.create(s.triage, %{title: "Before"})
    args = %{"thread" => "thread:" <> thread.id}

    assert {:ok, %{title: "After", change_id: cid}} =
             Tools.call(ctx, "thread_rename", Map.put(args, "title", "After"))

    audited(ctx, cid, "thread.rename " <> thread.id)

    assert %{"title" => "Before", "new" => %{"title" => "After"}} =
             history(cid, "threads", thread.id)

    assert {:ok, %{changes: changes}} = Tools.call(ctx(ctx.session), "status.since", %{})
    assert Enum.any?(changes, &(&1[:reason] == "thread.rename " <> thread.id))
    assert Threads.get(thread.id).title_source == :agent

    for {action, field, set?} <- [
          {"settle", :settled_at, true},
          {"unsettle", :settled_at, false},
          {"archive", :archived_at, true},
          {"unarchive", :archived_at, false}
        ] do
      name = "thread." <> action
      assert {:ok, %{change_id: cid}} = Tools.call(ctx, name, args)
      audited(ctx, cid, name <> " " <> thread.id)
      audit = history(cid, "threads", thread.id)
      key = Atom.to_string(field)
      assert Map.fetch!(audit, key) != Map.fetch!(audit["new"], key)
      assert is_nil(Map.fetch!(Threads.get(thread.id), field)) == not set?
    end
  end

  @tag spec: "ontic.tools.thread_lifecycle"
  test "neither domain nor project boundaries nor helper grants permit a write", %{seeded: s} do
    ctx = caller(s)
    {:ok, thread} = Threads.create(s.triage, %{title: "Before"})
    args = %{"thread" => thread.id, "title" => "After"}

    helper =
      ctx(
        session!(Agents.get("helper"), %{
          kind: :helper,
          profile: "work",
          domain: :work,
          parent_session_id: ctx.session.id,
          project_id: s.triage.id
        })
      )

    other = %{ctx | session: %{ctx.session | project_id: Ecto.UUID.generate()}}

    assert helper.scope == ctx.scope
    assert {:error, "A helper cannot manage threads."} = Tools.call(helper, "thread.rename", args)
    assert {:error, _} = Tools.call(other, "thread.rename", args)
    assert {:error, _} = Tools.call(ctx, "thread.rename", %{args | "title" => " "})
    assert Threads.get(thread.id).title == "Before"
    refute Repo.get_by(Change, reason: "thread.rename " <> thread.id)
  end

  @tag spec: "ontic.tools.thread_lifecycle"
  @tag spec: "ontic.runtime.session.req.recovery"
  test "same-project sessions can settle and archive a running chat, out-of-project cannot, and archiving stops recovery",
       %{
         seeded: s
       } do
    ctx = caller(s)

    assert {:ok, %{thread: opened}} =
             Tools.call(ctx, "thread.open", %{
               "project" => "triage",
               "brief" => "!hang",
               "title" => "Busy"
             })

    args = %{"thread" => opened.key}
    assert eventually(fn -> Repo.get!(Session, opened.session).status == :running end)
    outsider = ctx(session!(s.chief, %{domain: :personal, profile: "personal"}))
    assert {:error, _} = Ontic.Threads.Lifecycle.run(outsider, "thread.archive", opened.key, %{})
    assert {:ok, %{settled: true}} = Tools.call(ctx, "thread.settle", args)
    snapshot = Repo.get!(Session, opened.session)
    assert snapshot.status == :running
    id = snapshot.thread_id
    Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Agents.Presence.topic())
    Phoenix.PubSub.subscribe(Ontic.PubSub, Threads.topic(id))
    assert {:ok, %{archived: true}} = Tools.call(ctx, "thread.archive", args)
    assert_received {:thread_changed, {:thread, ^id}}
    refute_received {:thread_changed, {:thread, ^id}}
    assert_received {:thread_tucked, ^id}
    refute_received {:thread_tucked, ^id}
    ended = Repo.reload!(snapshot)
    assert ended.end_reason == :finished

    assert [{opened.session, :ended}] ==
             Runtime.Recovery.run([snapshot], fn _ -> flunk("archived chat relaunched") end)

    assert Repo.reload!(snapshot) == ended
    assert Runtime.Inbox.waiting(opened.session) == []
  end

  @tag spec: "ontic.tools.thread_lifecycle"
  @tag spec: "ontic.runtime.floor.unguarded_ends_session"
  test "a checked MCP result queued before archive timeout cannot raise a safety alert",
       %{seeded: s, log: log} do
    {:ok, thread} = Threads.create(s.triage, %{permission: :run_free})
    id = start!(s.pm, thread_id: thread.id, permission: :run_free)
    say!(id, "m-1", "!tool mcp__slack__slack_search_messages topic\n!hang")
    await_event(id, {:tool_started, %{call_id: "call-1"}})
    {pid, ref} = monitor!(id)
    assert %{os_pid: os_pid, core: %{mode: :run_free}} = :sys.get_state(pid)
    :ok = Rows.checked!(id, "call-1", :allow)
    assert Rows.checked?(id, "call-1")
    :sys.suspend(pid)

    try do
      harness_event(pid, os_pid, %{event: "tool_updated", call_id: "call-1", status: "completed"})
      archived = Repo.update!(Ecto.Changeset.change(thread, archived_at: DateTime.utc_now()))

      Runtime.with_launch_lock({:thread, thread.id}, fn ->
        Threads.finish_agent_archive(archived, 0)
      end)

      refute Rows.checked?(id, "call-1")
    after
      :sys.resume(pid)
    end

    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000
    assert Ontic.Pending.list_open(DateTime.utc_now(), kind: :unguarded_session) == []
    assert Ontic.FakeHarness.entries(log, "permission_mode") == []
    assert Repo.get!(Session, id).end_reason == :finished
  end

  @tag spec: "ontic.tools.thread_lifecycle"
  test "archive timeout blocks a queued prompt and revokes token and gate", ctx do
    archive_queued_completion(ctx, :timeout)
  end

  @tag spec: "ontic.runtime.session.req.session_records"
  test "archive blocks a buffered prompt when the harness becomes ready", ctx do
    Ontic.TestEnv.put(Ontic.FakeHarness, delay_ready: true)
    archive_queued_completion(ctx, :handshake)
  end

  defp archive_queued_completion(%{seeded: s, log: log}, ordering) do
    {:ok, thread} = Threads.create(s.triage, %{title: "Slow shutdown"})
    id = thread.id
    sid = start!(s.pm, thread_id: id)
    say!(sid, "archive-race", "!hang")
    await_status(sid, :running)
    assert Runtime.Records.open_turn(sid)
    {:ok, token} = Tokens.issue(sid)
    assert {:ok, _} = Tokens.session_for(token)
    {pid, ref} = monitor!(sid)
    os_pid = :sys.get_state(pid).os_pid

    if ordering == :handshake do
      assert :sys.get_state(pid).hstate.buffered_prompt
    else
      assert eventually(fn ->
               Enum.any?(Ontic.FakeHarness.prompts(log), &(&1["id"] == "archive-race"))
             end)
    end

    if ordering == :timeout do
      harness_event(pid, os_pid, %{event: "work_started", work_id: "subagent"})

      harness_event(pid, os_pid, %{
        event: "approval_requested",
        request_id: "req",
        work_id: "subagent",
        tool: "Bash"
      })

      await_status(sid, :waiting)
      assert :sys.get_state(pid).core.approvals["req"].work_id == "subagent"
    end

    say!(sid, "queued", "Do not dispatch")
    assert [%{message_id: "queued"}] = :sys.get_state(pid).core.queue
    :sys.suspend(pid)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Agents.Presence.topic())
    Phoenix.PubSub.subscribe(Ontic.PubSub, Threads.topic(id))

    archived =
      try do
        if ordering == :handshake,
          do: harness_event(pid, os_pid, %{event: "ready"}),
          else: harness_event(pid, os_pid, %{event: "turn_done", turn: 1, stop: "end_turn"})

        archived =
          thread |> Ecto.Changeset.change(archived_at: DateTime.utc_now()) |> Repo.update!()

        if ordering == :timeout do
          gate_token =
            Enum.find(Ontic.FakeHarness.starts(log), &(&1["session"] == sid))["env"][
              "ONTIC_MCP_TOKEN"
            ]

          assert {:ok, _} = Rows.authorize(sid, gate_token)
          :ok = Rows.allow_session!(sid, "archive-test")

          assert :ok =
                   Runtime.with_launch_lock({:thread, id}, fn ->
                     Threads.finish_agent_archive(archived, 0)
                   end)

          assert :error = Tokens.session_for(token)
          assert :error = Rows.authorize(sid, gate_token)
          refute Rows.get(sid)
          refute Rows.session_allowed?(sid, "archive-test")
          assert {:deny, _} = Runtime.Gate.answer(%{tool: "Read"}, %{session_id: sid})
          assert {:deny, _} = Runtime.Gate.ask(%{tool: "Read"}, %{session_id: sid})
          assert %{status: :ended, end_reason: :finished} = Repo.get!(Session, sid)
        end

        archived
      after
        :sys.resume(pid)
      end

    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000

    if ordering != :timeout do
      refute_received {:thread_changed, {:thread, ^id}}

      assert :ok =
               Runtime.with_launch_lock({:thread, id}, fn ->
                 Threads.finish_agent_archive(archived)
               end)
    end

    assert :error = Tokens.session_for(token)
    assert_received {:session, ^sid, {:status, :ended}}
    refute_received {:session, ^sid, {:status, :idle}}
    refute_received {:session, ^sid, {:status, :running}}
    assert %{status: :ended, end_reason: :finished, ended_at: ended_at} = Repo.get!(Session, sid)

    assert %{seq: 1, stop_reason: "finished", ended_at: ^ended_at} =
             Runtime.Records.last_turn(sid)

    refute Runtime.Records.open_turn(sid)
    assert [%{message_id: "queued"}] = Runtime.Inbox.waiting(sid)
    if ordering == :handshake, do: assert(Ontic.FakeHarness.prompts(log) == [])
    refute Enum.any?(Ontic.FakeHarness.prompts(log), &(&1["id"] == "queued"))
    assert_received {:thread_changed, {:thread, ^id}}
    assert_received {:thread_tucked, ^id}
  end

  defp harness_event(pid, os_pid, event) do
    send(pid, {:stdout, os_pid, Jason.encode!(event) <> "\n"})
  end

  @tag spec: "ontic.tools.thread_lifecycle"
  test "an open side chat prevents archive even without a main session", %{seeded: s} do
    ctx = caller(s)
    {:ok, thread} = Threads.create(s.triage, %{title: "In use"})
    assert {:ok, _} = SideChat.ask(thread, "!hang")
    pid = SideChat.whereis(thread.id)
    assert is_pid(pid)
    assert {:error, _} = Tools.call(ctx, "thread.archive", %{"thread" => thread.id})
    assert SideChat.whereis(thread.id) == pid
    refute Threads.get(thread.id).archived_at
    refute Repo.get_by(Change, reason: "thread.archive " <> thread.id)
    assert :ok = SideChat.close(thread.id)
  end

  @tag spec: "ontic.tools.thread_lifecycle"
  test "two standalone chats only manage their own thread" do
    {:ok, mine} = Threads.create_standalone(%{profile: "work"})
    {:ok, other} = Threads.create_standalone(%{profile: "work"})

    ctx =
      ctx(
        session!(Agents.get("plain"), %{
          thread_id: mine.id,
          domain: :work,
          profile: mine.profile,
          harness: mine.harness
        })
      )

    assert {:error, _} = Tools.call(ctx, "thread.settle", %{"thread" => other.id})
    refute Threads.get(other.id).settled_at
    assert {:ok, %{settled: true}} = Tools.call(ctx, "thread.settle", %{"thread" => "me"})
    assert Threads.get(mine.id).settled_at
  end

  @tag spec: "ontic.tools.thread_lifecycle"
  test "rename screens input, enforces single line, and keeps unscreened owner secrets out of audit",
       %{seeded: s} do
    ctx = caller(s)
    {:ok, thread} = Threads.create(s.triage, %{title: "Before"})

    rename = fn title ->
      Tools.call(ctx, "thread.rename", %{"thread" => thread.id, "title" => title})
    end

    Ontic.ToolsHelpers.unfinished_secrets()

    for break <- ["\n", "\r", "\u2028", <<0>>] do
      assert {:error, "Use a single line" <> _} = rename.("two" <> break <> "lines")
    end

    assert {:error, "The title did not pass" <> _} = rename.("Scan unavailable")
    Ontic.ToolsHelpers.use_secrets(impl: Ontic.FoundSecrets)
    assert {:error, "The title did not pass" <> _} = rename.(" ghp_test ")
    assert Threads.get(thread.id).title == "Before"
    refute Repo.get_by(Change, reason: "thread.rename " <> thread.id)

    secret = "ghp_private_owner_title"
    {:ok, owner_thread} = Threads.create(s.triage, %{title: secret}, by: :owner)

    assert {:ok, %{change_id: cid}} =
             Tools.call(ctx, "thread.rename", %{
               "thread" => owner_thread.id,
               "title" => "Reviewed"
             })

    assert %{"title" => "[redacted]", "new" => %{"title" => "Reviewed"}} =
             history(cid, "threads", owner_thread.id)

    refute audit_text(cid) =~ secret

    Ontic.ToolsHelpers.use_secrets(impl: __MODULE__)
    title = String.duplicate("a\u0301", 60)
    full = title <> " beyond the title"
    assert {:ok, %{title: ^full}} = rename.("  " <> full <> "  ")
    assert Threads.get(thread.id).title == full
    assert Threads.label(Threads.get(thread.id), "PM") == title
    assert_received {:screened, ^full, false}
    assert_received {:screened, "Before", false}
  end

  @tag spec: "ontic.helpers.settle"
  test "settling a processless helper withdraws its asks and messages, revokes bearer, and releases parent",
       %{seeded: s} do
    pm = start!(s.pm)
    ctx = ctx(Repo.get!(Session, pm))
    helper = helper!(ctx.session)
    id = helper.id
    {:ok, token} = Tokens.issue(id)
    hold = ask_hold!(helper, 502)

    assert {:ok, %{hold: msg_ref}} =
             Ontic.Messages.send(ctx(helper), s.chief.name, "Check", "messages.send")

    assert :ok = Helpers.watch(helper)
    assert Helpers.answering?(id)
    assert idle_hold?(pm)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    assert {:ok, %{change_id: cid}} = Tools.call(ctx, "helpers.settle", %{"session_id" => id})
    assert_receive {:session, ^id, {:status, :ended}}
    refute Helpers.answering?(id)
    refute idle_hold?(pm)
    assert :error = Tokens.session_for(token)
    assert Repo.reload!(hold).status == :withdrawn
    assert hold_item(hold).status == :settled
    assert %{status: :withdrawn} = msg_hold = Ontic.Holds.get(msg_ref)
    assert %{settled_change_id: ^cid, offers: []} = hold_item(msg_hold)
    assert Repo.get_by!(Turn, session_id: id, seq: 1).ended_at

    assert %{"status" => "running", "new" => %{"status" => "ended", "end_reason" => "finished"}} =
             history(cid, "sessions", id)
  end

  @tag spec: "ontic.helpers.settle"
  @tag spec: "ontic.runtime.session.req.recovery"
  test "boot recovery skips a resumable helper settled after the snapshot", %{seeded: s} do
    ctx = caller(s)

    snapshot =
      helper!(ctx.session, %{harness_session_id: "h-stale", pointer: %{"id" => "h-stale"}})

    id = snapshot.id
    assert Helpers.owed?(snapshot)
    assert {:ok, %{change_id: cid}} = Helpers.settle(ctx, id)
    ended = Repo.reload!(snapshot)
    assert ended.ended_at
    assert ended.end_reason == :finished

    assert [{^id, :ended}] =
             Runtime.Recovery.run([snapshot], fn _ -> flunk("settled helper relaunched") end)

    assert Repo.reload!(snapshot) == ended
    assert Repo.get_by!(Change, reason: "helpers.settle " <> id).id == cid
    refute Helpers.answering?(id)
    refute Runtime.whereis(id)
  end

  @tag spec: "ontic.helpers.settle"
  test "manual settlement refuses a lone /btw, delivers saved answer once, and is idempotent after closure",
       %{seeded: s, log: log} do
    pm = start!(s.pm)
    ctx = ctx(Repo.get!(Session, pm))
    Ontic.TestEnv.put(Ontic.FakeHarness, history: [%{role: :assistant, text: "Saved review."}])
    helper = helper!(ctx.session, %{status: :idle, pointer: %{"id" => "review"}})
    Runtime.Records.end_open_turn!(helper, "end_turn", DateTime.utc_now())

    {:ok, side} =
      Runtime.Inbox.put(helper.id, %{by: :owner, message_id: "side", text: "/btw Question"})

    assert {:ok, %{change_id: cid}} = Helpers.settle(ctx, helper.id)
    refused = Repo.reload!(side)
    assert is_nil(refused.text)
    assert refused.delivered_at == refused.inserted_at
    assert Runtime.Inbox.waiting(helper.id) == []
    audited(ctx, cid, "helpers.settle " <> helper.id)

    assert {:ok, %{change_id: nil}} = Helpers.settle(ctx, helper.id)
    assert eventually(fn -> Ontic.FakeHarness.prompts(log) != [] end)
    assert [prompt] = Ontic.FakeHarness.prompts(log)
    assert prompt["text"] =~ "Saved review."
    refute Helpers.owed?(helper)
  end

  @tag spec: "ontic.helpers.settle"
  test "only the parent in the same domain can stop a pending helper", %{seeded: s} do
    pm = start!(s.pm)
    ctx = ctx(Repo.get!(Session, pm))

    assert {:ok, %{session_id: id}} =
             Tools.call(ctx, "helpers.ask", %{"brief" => "!hang", "harness" => "claude"})

    args = %{"session_id" => id}

    assert {:error, _} =
             Tools.call(
               %{ctx | session: %{ctx.session | id: Ecto.UUID.generate()}},
               "helpers.settle",
               args
             )

    other_project = %{ctx | session: %{ctx.session | project_id: nil}}
    assert {:error, _} = Tools.call(other_project, "helpers.settle", args)
    assert {:error, _} = Tools.call(ctx, "helpers.settle", %{"session_id" => pm})
    refute Repo.get_by(Change, reason: "helpers.settle " <> id)
    assert [%{id: ^id}] = Helpers.live(pm)
    assert idle_hold?(pm)

    assert {:ok, %{change_id: cid}} = Tools.call(ctx, "helpers.settle", args)
    audited(ctx, cid, "helpers.settle " <> id)
    assert %{"new" => %{"status" => "ended"}} = history(cid, "sessions", id)
    assert_receive {:session, ^pm, {:helper, %{helper_id: ^id, outcome: :ended}}}, 5_000
    assert Helpers.live(pm) == []
    refute Helpers.answering?(id)
    assert eventually(fn -> not idle_hold?(pm) end)
  end

  @tag spec: "ontic.helpers.settle"
  @tag spec: "ontic.runtime.floor.ask_settles_on_end"
  test "offline settlement audits the withdrawn question without its text", %{seeded: s} do
    pm = start!(s.pm)
    ctx = ctx(Repo.get!(Session, pm))
    helper = helper!(ctx.session)
    question = "Which private customer account should we use?"
    row = %{agent_id: helper.agent_id, session_id: helper.id, project_id: helper.project_id}
    call = %{tool: "AskUserQuestion", questions: [%{"question" => question}]}
    {:ok, hold} = Ontic.Holds.open_question(row, call, "request")
    item = hold_item(hold)
    assert {:ok, %{change_id: cid}} = Helpers.settle(ctx, helper.id)
    assert Repo.reload!(hold).status == :withdrawn
    assert Repo.reload!(item).status == :settled
    assert history(cid, "holds", hold.id)
    refute audit_text(cid) =~ question
  end

  @tag spec: "ontic.tools.thread_lifecycle"
  @tag spec: "ontic.helpers.settle"
  test "Work profiles and revoked Personal callers cannot manage Personal threads or end helpers",
       %{seeded: s} do
    {:ok, thread} = Threads.create_standalone(%{title: "Private", profile: "personal"})

    work_ctx =
      ctx(session!(Agents.get("plain"), %{thread_id: thread.id, profile: "work", domain: :work}))

    assert {:error, "No thread in your project has that id."} =
             Tools.call(work_ctx, "thread.settle", %{"thread" => "me"})

    refute Threads.get(thread.id).settled_at

    parent = caller(s)
    personal_helper = helper!(parent.session, %{profile: "personal", domain: :personal})

    assert {:error, "No helper of this session has that id."} =
             Tools.call(parent, "helpers.settle", %{"session_id" => personal_helper.id})

    refute Session.ended?(Repo.reload!(personal_helper))

    # Revoking a Personal profile to Work immediately blocks stale Personal callers
    profile = "revoked-#{System.unique_integer([:positive])}"
    assert {:ok, _} = Domains.set_profile_domain(:owner, {:claude, profile}, :personal)

    {:ok, rev_thread} =
      Threads.create_standalone(%{harness: :claude, profile: profile, title: "Secret"})

    rev_session =
      session!(Agents.get("plain"), %{
        thread_id: rev_thread.id,
        harness: :claude,
        profile: profile,
        domain: :personal
      })

    rev_ctx = ctx(rev_session)
    rev_parent = session!(s.pm, %{harness: :claude, profile: profile, domain: :personal})
    rev_parent_ctx = ctx(rev_parent)
    work_helper = helper!(rev_parent)

    assert {:ok, _} = Domains.set_profile_domain(:owner, {:claude, profile}, :work)

    assert {:error, "No thread in your project has that id."} =
             Tools.call(rev_ctx, "thread.settle", %{"thread" => "me"})

    assert {:error, _} =
             Tools.call(rev_parent_ctx, "helpers.settle", %{"session_id" => work_helper.id})

    refute Session.ended?(Repo.reload!(work_helper))
  end

  @tag spec: "ontic.tools.thread_lifecycle"
  @tag spec: "ontic.workers.stop"
  test "the PM that started a worker archives its thread by ref; another agent cannot", %{
    seeded: s
  } do
    ctx = caller(s)
    ref = crashed_worker!(s)

    args = %{"thread" => ref}
    missing = {:error, "No thread in your project has that id."}

    chief = ctx(session!(s.chief, %{project_id: s.triage.id}))
    assert Tools.call(chief, "thread.archive", args) == missing
    assert Tools.call(ctx, "thread.archive", %{"thread" => ref <> "x"}) == missing
    assert Tools.call(ctx, "thread.settle", args) == missing
    refute Ontic.Workers.get(ref).stopped_at

    assert {:ok, %{key: ^ref, title: "Archived work", archived: true}} =
             Tools.call(ctx, "thread.archive", args)

    assert %{stopped_at: %DateTime{}, stopped_by_agent_id: by} = Ontic.Workers.get(ref)
    assert by == s.pm.id
    assert {:ok, %{archived: true}} = Tools.call(ctx, "thread.archive", args)
  end

  @tag spec: "ontic.tools.thread_lifecycle"
  test "a work session cannot archive its agent's personal worker, nor a revoked Personal caller any worker",
       %{seeded: s} do
    missing = {:error, "No thread in your project has that id."}
    work = caller(s)

    # Even the session that started it hears only that it is missing.
    personal =
      crashed_worker!(s, %{
        domain: :personal,
        project_id: nil,
        started_by_session_id: work.session.id
      })

    assert Tools.call(work, "thread.archive", %{"thread" => personal}) == missing
    refute Ontic.Workers.get(personal).stopped_at

    profile = "revoked-#{System.unique_integer([:positive])}"
    assert {:ok, _} = Domains.set_profile_domain(:owner, {:claude, profile}, :personal)
    attrs = %{harness: :claude, profile: profile, domain: :personal}
    revoked = ctx(session!(s.pm, attrs))
    ref = crashed_worker!(s)
    assert {:ok, _} = Domains.set_profile_domain(:owner, {:claude, profile}, :work)

    assert Tools.call(revoked, "thread.archive", %{"thread" => ref}) == missing
    refute Ontic.Workers.get(ref).stopped_at
    assert {:ok, %{archived: true}} = Tools.call(work, "thread.archive", %{"thread" => ref})
  end

  # A worker the PM started whose session crashed.
  defp crashed_worker!(s, attrs \\ %{}) do
    ref = "bw-ar#{System.unique_integer([:positive])}"

    session =
      session!(s.worker, %{
        kind: :worker,
        ticket_ref: ref,
        status: :ended,
        end_reason: :crashed,
        project_id: s.triage.id
      })

    row = %Ontic.Workers.Worker{
      ticket_ref: ref,
      title: "Archived work",
      repo: "/tmp/triage",
      project_id: s.triage.id,
      domain: :work,
      status: :started,
      session_id: session.id,
      session_ids: [session.id],
      started_by_agent_id: s.pm.id
    }

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "A worker for the test", fn _change ->
        {:ok, Repo.insert!(struct!(row, attrs))}
      end)

    ref
  end

  defp audit_text(cid) do
    rows =
      Repo.all(
        from r in "change_rows",
          where: r.change_id == type(^cid, Ecto.UUID),
          select: type(r.old, :map)
      )

    Jason.encode!([Repo.get!(Change, cid).reason | rows])
  end

  defp helper!(parent, attrs \\ %{}) do
    session!(
      Agents.get("helper"),
      Map.merge(
        %{
          kind: :helper,
          parent_session_id: parent.id,
          harness: :claude,
          profile: "work",
          domain: :work,
          project_id: parent.project_id
        },
        attrs
      )
    )
  end

  defp history(change_id, table, id) do
    Repo.one!(
      from r in "change_rows",
        where:
          r.change_id == type(^change_id, Ecto.UUID) and r.table_name == ^table and
            r.row_id == ^id,
        select: type(r.old, :map)
    )
  end

  defp idle_hold?(pm) do
    core = :sys.get_state(Ontic.Runtime.whereis(pm)).core
    Ontic.Runtime.Session.Core.idle_hold?(core)
  end
end
