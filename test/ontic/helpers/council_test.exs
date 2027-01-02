defmodule Ontic.Helpers.CouncilTest do
  # helpers.council from a live parent on the fake harness: members launched
  # side by side in their own workdirs, one message to the parent when every
  # seat settles, a seat that failed to launch, a member that crashed, a
  # restart that settles a seat without a false owed answer, and refusals
  # that write nothing (ontic.helpers.council).
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  import Ontic.ToolsHelpers, only: [use_secrets: 1, put_env: 2]

  alias Ontic.{Agents, FakeHarness, Helpers, Paths, Repo, Runtime, Tools}
  alias Ontic.Runtime.{Inbox, Launch, Recovery, Records}
  alias Ontic.Runtime.Session.Core
  alias Ontic.Sessions.Session

  @tag spec: "ontic.helpers.council_one_message"
  @tag spec: "ontic.helpers.answer_returns"
  test "both return paths keep the whole answer and link to the helper" do
    answer = String.duplicate("Evidence. ", 2100) <> "Conclusion."

    seat = %Session{
      id: Ecto.UUID.generate(),
      model: "opus",
      council_topic: "Review",
      council_outcome: :answered
    }

    outcome = {:answered, answer}
    {single, _} = Helpers.words("Reviewer", seat.id, outcome)
    council = Helpers.council_words([seat], seat.id, outcome)

    for text <- [single, council] do
      assert text =~ answer <> "\n\nIts thread: " <> Helpers.thread_url(seat.id)
    end
  end

  @four [
    %{"harness" => "claude", "effort" => "xhigh", "role" => "skeptic"},
    %{"harness" => "codex"},
    %{"harness" => "antigravity", "profile" => "personal"},
    %{"harness" => "grok", "profile" => "personal"}
  ]

  defp council(parent_id, args),
    do: Tools.call(Ontic.ToolsHelpers.ctx(Repo.get!(Session, parent_id)), "helpers.council", args)

  defp seats(council_id),
    do:
      Repo.all(
        from s in Session, where: s.council_id == ^council_id, order_by: [asc: s.council_position]
      )

  defp helpers(parent_id),
    do:
      Repo.all(from s in Session, where: s.kind == :helper and s.parent_session_id == ^parent_id)

  defp said(log, session_id) do
    for p <- FakeHarness.prompts(log), p["session"] == session_id, do: p["text"]
  end

  defp summaries(log, pm), do: Enum.filter(said(log, pm), &(&1 =~ "helpers.council. Not from"))

  defp work(session_id), do: :sys.get_state(Runtime.whereis(session_id)).core.work

  defp stored(text),
    do: [%{message_id: "a1", role: :assistant, text: text, tools: [], at: nil}]

  defp seat_row!(s, pm, council_id, position, attrs) do
    template = Agents.get("helper")

    Records.create!(
      Map.merge(
        %{
          agent_id: template.id,
          agent_version_id: Agents.current_version(template).id,
          kind: :helper,
          harness: :claude,
          model: "opus",
          profile: "work",
          domain: :work,
          project_id: s.triage.id,
          cwd: Paths.workdir("triage"),
          parent_session_id: pm,
          started_at: DateTime.utc_now(),
          council_id: council_id,
          council_topic: "the retry plan",
          council_position: position,
          council_outcome: :running
        },
        attrs
      )
    )
  end

  @tag spec: "ontic.helpers.models_catalog"
  @tag spec: "ontic.helpers.council"
  test "council checks each profile's catalog before launching any seat", %{seeded: s} do
    pm = start!(s.pm)

    Ontic.Harness.Models.Catalog.put_for_test(:codex, "personal", [
      %{id: "gpt-preview", efforts: ["high"]}
    ])

    member = %{
      "harness" => "codex",
      "profile" => "personal",
      "model" => "gpt-preview",
      "effort" => "high"
    }

    run = fn second ->
      council(pm, %{
        "topic" => "review",
        "brief" => "!hang",
        "members" => [%{"harness" => "codex", "profile" => "work"}, second]
      })
    end

    assert {:error, "Member 2: Codex has no model unknown." <> _} =
             run.(%{member | "model" => "unknown"})

    assert {:error, "Member 2: GPT-Preview has no effort level low. It takes high."} =
             run.(%{member | "effort" => "low"})

    assert helpers(pm) == []
    assert {:ok, answer} = run.(member)

    assert [
             %{profile: "work", model: "gpt-6.3-astra"},
             %{profile: "personal", model: "gpt-preview", effort: :high}
           ] = seats(answer.council_id)
  end

  @tag spec: "ontic.helpers.daybreak"
  test "Daybreak is each member's own, and one that cannot have it stops the council", %{
    seeded: s
  } do
    pm = start!(s.pm)

    Ontic.Harness.Models.Catalog.put_for_test(:codex, "work", [
      %{id: "gpt-6.3-astra"},
      %{id: "gpt-6-sol", daybreak: "daybreakBlue"}
    ])

    plain = %{"harness" => "codex", "profile" => "work"}
    with_it = Map.put(plain, "daybreak", true)
    run = &council(pm, %{"topic" => "review", "brief" => "!hang", "members" => &1})

    assert {:error, "Member 2: The Codex login work has no Daybreak for gpt-6.3-astra" <> _} =
             run.([plain, Map.put(with_it, "model", "gpt-6.3-astra")])

    assert helpers(pm) == []
    assert {:ok, answer} = run.([plain, with_it])
    assert [%{daybreak: false}, %{daybreak: true, model: "gpt-6-sol"}] = answer.members

    assert [%{access_program: nil}, %{access_program: "daybreakBlue"}] = seats(answer.council_id)
  end

  @tag spec: "ontic.helpers.council"
  @tag spec: "ontic.helpers.council_one_message"
  @tag spec: "ontic.runtime.session.req.council_seat"
  test "a council of four harnesses launches in sibling workdirs and wakes its parent once",
       %{seeded: s, log: log} do
    topic = String.duplicate("retry ", 30) <> "plan"
    role = String.duplicate("careful ", 20) <> "skeptic"
    reply = "The plan holds. " <> String.duplicate("Evidence. ", 550) <> "Conclusion."
    put_env(FakeHarness, history: stored(reply))
    pm = start!(s.pm)

    assert {:ok, answer} =
             council(pm, %{
               "topic" => topic,
               "brief" => "!reply " <> reply,
               "members" => put_in(@four, [Access.at(0), "role"], role)
             })

    assert answer.topic == topic
    rows = seats(answer.council_id)
    assert Enum.map(rows, & &1.council_position) == [0, 1, 2, 3]
    assert Enum.map(rows, & &1.harness) == [:claude, :codex, :antigravity, :grok]
    assert Enum.map(rows, & &1.council_role) == [role, nil, nil, nil]
    assert Enum.all?(rows, &(&1.parent_session_id == pm and &1.council_topic == topic))

    # Each member runs in its own workdir beside its siblings'.
    cwds = Enum.map(rows, & &1.cwd)
    assert cwds == Enum.map(rows, &Paths.helper_workdir("triage", &1.id))
    assert length(Enum.uniq(cwds)) == 4

    # No work item on the parent for any member.
    assert work(pm) == %{}

    assert eventually(
             fn -> Enum.all?(seats(answer.council_id), &(&1.council_outcome == :answered)) end,
             10_000
           )

    assert eventually(fn -> summaries(log, pm) != [] end)
    assert [summary] = summaries(log, pm)
    assert summary =~ "Council on #{topic}: 4 of 4 answered."
    assert summary =~ "Claude Opus xhigh, #{role}, answered:\n\nThe plan holds."

    for row <- rows do
      assert summary =~ reply <> "\n\nIts thread: " <> Helpers.thread_url(row.id)
    end

    refute Enum.any?(said(log, pm), &(&1 =~ "helpers.answer"))

    assert eventually(fn -> Enum.all?(rows, &(Runtime.whereis(&1.id) == nil)) end, 10_000)
    assert Enum.all?(seats(answer.council_id), &(&1.end_reason == :finished))
    refute Map.has_key?(Ontic.Agents.Presence.helpers(), {:chat, s.pm.id})

    # Settled seats never come back as owed.
    refute Enum.any?(seats(answer.council_id), &Helpers.owed?/1)

    assert Repo.exists?(
             from r in Ontic.Runtime.Inbox.Row,
               where: r.message_id == ^Helpers.council_message_id(answer.council_id)
           )
  end

  @tag spec: "ontic.helpers.council"
  test "a seat that fails to launch ends at once and the rest still answer as one message",
       %{seeded: s, fake: fake, log: log} do
    put_env(Launch, shim_dir: fake.shims)
    put_env(FakeHarness, history: stored("Fine by me."))
    pm = start!(s.pm)

    assert {:ok, answer} =
             council(pm, %{
               "topic" => "the retry plan",
               "brief" => "!reply Fine by me.",
               "members" => [
                 %{"harness" => "claude"},
                 %{"harness" => "grok", "profile" => "personal"}
               ]
             })

    assert [%{session_id: id, error: nil}, %{error: why}] = answer.members
    assert is_binary(id) and why =~ "did not start"

    assert [_claude, %Session{status: :ended, end_reason: :error, council_outcome: :ended}] =
             seats(answer.council_id)

    assert eventually(fn -> summaries(log, pm) != [] end)
    assert [summary] = summaries(log, pm)
    assert summary =~ "Council on the retry plan: 1 of 2 answered."
    assert summary =~ "Grok"
    assert summary =~ "ended without an answer: it hit an error."
  end

  @tag spec: "ontic.helpers.council"
  test "members that crash or stop settle their seats and the parent hears once",
       %{seeded: s, log: log} do
    pm = start!(s.pm)

    {:ok, answer} =
      council(pm, %{
        "topic" => "the retry plan",
        "brief" => "!hang",
        "members" => [%{"harness" => "claude"}, %{"harness" => "codex"}]
      })

    [a, b] = Enum.map(answer.members, & &1.session_id)
    assert eventually(fn -> said(log, a) != [] and said(log, b) != [] end)
    assert Helpers.answering?(a) and Helpers.answering?(b)

    [{pid, {^a, _jti}}] = Registry.lookup(Ontic.Runtime.Registry, {:session, a})
    kill!(pid)
    assert eventually(fn -> Repo.get!(Session, a).council_outcome == :ended end)
    assert summaries(log, pm) == []

    assert eventually(fn -> :sys.get_state(Runtime.whereis(b)).core.status == :running end)
    :ok = Runtime.stop_turn(b)

    assert eventually(fn -> summaries(log, pm) != [] end)
    assert [summary] = summaries(log, pm)
    assert summary =~ "0 of 2 answered."
    assert summary =~ "ended without an answer: it crashed."
    assert summary =~ "ended without an answer: its turn was stopped."
  end

  @tag spec: "ontic.helpers.council_one_message"
  @tag spec: "ontic.helpers.restart_ends_helper"
  test "a restart settles a running seat, reads answers from storage and owes nothing after",
       %{seeded: s, log: log} do
    pm = start!(s.pm)
    await_event(pm, {:session_started, _})
    cid = Ecto.UUID.generate()
    put_env(FakeHarness, histories: %{"hs-answered" => stored("Stored before the restart.")})

    answered =
      seat_row!(s, pm, cid, 0, %{
        status: :idle,
        council_outcome: :answered,
        harness_session_id: "hs-answered",
        pointer: %{"id" => "hs-answered"}
      })

    record_turn(answered, [answer_delta(), {:turn_done, %{stop: :end_turn}}])
    running = seat_row!(s, pm, cid, 1, %{status: :running, harness_session_id: nil})
    assert Helpers.owed?(running)
    refute Helpers.owed?(answered)

    Recovery.run([answered, running], fn _row -> {:error, :no} end)

    assert eventually(fn -> summaries(log, pm) != [] end)
    assert [summary] = summaries(log, pm)
    assert summary =~ "1 of 2 answered."
    assert summary =~ "Claude Opus, answered:\n\nStored before the restart."
    assert summary =~ "ended without an answer: Ontic restarted."

    # A second restart finds nothing owed and sends nothing more.
    rows = seats(cid)
    refute Enum.any?(rows, &Helpers.owed?/1)
    Recovery.run(Enum.reject(rows, &Session.ended?/1), fn _row -> {:error, :no} end)
    :ok = Helpers.finish_council_member(cid, running.id, {:ended, :host_restarted})
    _ = :sys.get_state(Runtime.whereis(pm))
    assert [_one] = summaries(log, pm)
  end

  @tag spec: "ontic.helpers.council_one_message"
  test "early answers stay live and unchanged until the parent receives the council", %{
    seeded: s,
    log: log
  } do
    pm = start!(s.pm)

    {:ok, %{council_id: cid, members: [first, last]}} =
      council(pm, %{
        "topic" => "the retry plan",
        "brief" => "!hang",
        "members" => [%{"harness" => "claude"}, %{"harness" => "codex"}]
      })

    a = first.session_id
    b = last.session_id
    assert eventually(fn -> said(log, a) != [] and said(log, b) != [] end)
    :ok = Runtime.send_message(a, "first", "!reply Original answer.")
    :ok = Runtime.stop_turn(a)
    assert eventually(fn -> Repo.get!(Session, a).council_outcome == :answered end)
    assert %{status: :idle} = Runtime.info(a)
    assert Inbox.message_ids(pm) == []
    assert summaries(log, pm) == []
    assert Helpers.council_words(seats(cid)) =~ "Original answer."

    :ok = Runtime.send_message(a, "another", "!reply Later reply.")
    assert eventually(fn -> length(said(log, a)) == 3 and Runtime.info(a).status == :idle end)
    put_env(FakeHarness, history: stored("Later reply."))
    :ok = Runtime.send_message(b, "last", "!reply Last answer.")
    :ok = Runtime.stop_turn(b)

    assert eventually(fn -> summaries(log, pm) != [] end)
    assert [summary] = summaries(log, pm)
    assert summary =~ "Original answer."
    assert summary =~ "Last answer."
    refute summary =~ "Later reply."
    assert eventually(fn -> Helpers.live(pm) == [] end)
  end

  @tag spec: "ontic.helpers.council_one_message"
  @tag spec: "ontic.helpers.restart_ends_helper"
  @tag spec: "ontic.deploy.req.ship_waits_for_quiet"
  test "a follow-up during blocked delivery cannot replace the original answer on restart", %{
    seeded: s
  } do
    parent = Ontic.ToolsHelpers.session!(s.pm, %{status: :idle})
    cid = Ecto.UUID.generate()
    a = seat_row!(s, parent.id, cid, 0, %{status: :idle, pointer: %{"id" => "first"}})

    put_env(FakeHarness,
      resumable: false,
      histories: %{
        "first" =>
          [%{role: :user, text: "Brief"}] ++
            stored("Working.") ++
            stored("First.") ++
            stored("  ") ++ [%{role: :user, text: "Follow-up"}] ++ stored("Later."),
        "last" =>
          [%{role: :user, text: "Brief"}] ++
            stored("Last.") ++ [%{role: :user, text: "Follow-up"}] ++ stored("Replacement.")
      }
    )

    b =
      seat_row!(s, parent.id, cid, 1, %{
        status: :idle,
        harness_session_id: "last",
        pointer: %{"id" => "last"}
      })

    record_turn(b, [answer_delta(), {:turn_done, %{stop: :end_turn}}])
    record_turn(a, [answer_delta(), {:turn_done, %{stop: :end_turn}}])
    :ok = Helpers.finish_council_member(cid, a.id, {:answered, "First."})

    # Stop delivery at the parent call, before its inbox write.
    {:ok, _} = Registry.register(Runtime.Registry, {:session, parent.id}, parent.id)
    {:ok, _} = Registry.register(Runtime.Registry, {:session, b.id}, b.id)
    task = Task.async(fn -> Helpers.finish_council_member(cid, b.id, {:answered, "Last."}) end)
    assert_receive {:"$gen_call", _, {:message, %{text: text}}}, 5_000
    assert text =~ "2 of 2 answered."
    assert text =~ "First."
    assert text =~ "Last."
    refute text =~ "Working."
    refute text =~ "Later."
    assert Repo.reload!(b).council_outcome == :running
    assert Helpers.owed?(Repo.reload!(b))
    assert %{quiet: false, waiting_on: ["1 helper running"]} = Ontic.Ops.Quiet.report()
    refute Helpers.council_message_id(cid) in Inbox.message_ids(parent.id)
    follow_up(b)
    {:ok, late} = Inbox.put(b.id, %{by: :owner, message_id: "later", text: "One more question"})
    assert DateTime.after?(late.inserted_at, Records.last_turn(b.id).ended_at)
    Task.shutdown(task, :brutal_kill)
    Registry.unregister(Runtime.Registry, {:session, b.id})

    recovery =
      Task.async(fn -> Recovery.run([Repo.reload!(b)], fn _ -> flunk("already answered") end) end)

    assert_receive {:"$gen_call", from, {:message, message}}, 5_000
    assert message.text == text
    refute message.text =~ "Replacement."
    {:ok, _} = Inbox.put(parent.id, message)
    GenServer.reply(from, :ok)
    assert [{_, :finished}] = Task.await(recovery)
    for seat <- [a, b], do: assert(%{status: :ended, end_reason: :finished} = Repo.reload!(seat))
    assert Repo.reload!(b).council_outcome == :answered
    refute Helpers.owed?(Repo.reload!(b))
    assert Ontic.Ops.Quiet.report().quiet
    assert [_] = Inbox.waiting(parent.id)
    assert Inbox.message_ids(parent.id) == [Helpers.council_message_id(cid)]
    :ok = Helpers.finish_council_member(cid, b.id, {:answered, "Duplicate."})
    refute_received {:"$gen_call", _, {:message, _}}
  end

  @tag spec: "ontic.helpers.no_answer"
  @tag spec: "ontic.helpers.restart_ends_helper"
  @tag spec: "ontic.runtime.session.req.helper_kind_and_effort"
  test "recovery rejects progress before a terminal notice and reads limit and refusal answers",
       %{seeded: s, log: log} do
    pm = start!(s.pm)
    await_event(pm, {:session_started, _})
    cid = Ecto.UUID.generate()
    answers = [:max_tokens, :max_turn_requests, :refusal]
    stops = [:end_turn, :cancelled | answers]
    histories = Map.new(stops, fn stop -> {to_string(stop), stored("Text for #{stop}.")} end)
    put_env(FakeHarness, resumable: false, histories: histories)

    rows =
      for {stop, index} <- Enum.with_index(stops) do
        id = to_string(stop)
        seat = seat_row!(s, pm, cid, index, %{harness_session_id: id, pointer: %{"id" => id}})
        text = {:text_delta, %{message_id: "a1", text: "Text for #{stop}."}}
        notice = {:notice, %{text: "Harness notice", severity: :error}}

        events =
          case stop do
            :end_turn -> [text, notice]
            :cancelled -> [text]
            :max_tokens -> [text, notice, {:tool_started, %{call_id: "t", name: "Read"}}]
            _ -> [notice, text]
          end

        record_turn(
          seat,
          events ++ [{:notice, %{text: Core.ask_text()}}, {:turn_done, %{stop: stop}}]
        )

        Repo.reload!(seat)
      end

    assert Records.last_turn(hd(rows).id).stop_reason == "turn_error"
    Recovery.run(rows, fn _ -> flunk("completed seats must not relaunch") end)
    assert eventually(fn -> summaries(log, pm) != [] end)
    assert [summary] = summaries(log, pm)
    assert summary =~ "3 of 5 answered."
    assert summary =~ "its turn ended with an error"
    assert summary =~ "its turn was stopped"
    refute summary =~ "Text for cancelled."
    refute summary =~ "Text for end_turn."
    for stop <- answers, do: assert(summary =~ "Text for #{stop}.")

    assert Enum.map(seats(cid), & &1.council_outcome) == [
             :ended,
             :ended,
             :answered,
             :answered,
             :answered
           ]
  end

  @tag spec: "ontic.helpers.restart_ends_helper"
  @tag spec: "ontic.runtime.session.req.inbox_survives_restart"
  test "recovery replays a steer waiting at the idle write before settling a cancelled seat",
       ctx do
    replay_steer(ctx, :idle)
  end

  @tag spec: "ontic.helpers.restart_ends_helper"
  @tag spec: "ontic.runtime.session.req.inbox_survives_restart"
  test "history finds the continuation answer after a crash before or after prompt send",
       %{seeded: s, log: log} do
    pm = start!(s.pm)
    await_event(pm, {:session_started, _})
    cid = Ecto.UUID.generate()
    seat_row!(s, pm, cid, 0, %{status: :ended, end_reason: :crashed, council_outcome: :ended})
    seat = seat_row!(s, pm, cid, 1, %{harness_session_id: "crash", pointer: %{"id" => "crash"}})
    {:ok, prompt} = Inbox.put(seat.id, %{by: :owner, message_id: "initial", text: "First"})

    Repo.transaction(fn ->
      record_turn(seat, [])
      Inbox.delivered!(prompt.id)
    end)

    assert %{seq: 1} = Records.open_turn(seat.id)
    assert [] = Inbox.waiting(seat.id)
    launch = fn row -> Runtime.start_session(row.agent_id, resume: row) end
    assert [{seat.id, :resumed}] == Recovery.run([Repo.reload!(seat)], launch)
    assert eventually(fn -> summaries(log, pm) != [] end)
    assert eventually(fn -> is_nil(Runtime.whereis(seat.id)) end)
    assert eventually(fn -> is_nil(Helpers.Watcher.council_answer(seat.id)) end)
    assert [continuation] = said(log, seat.id)
    assert continuation =~ Recovery.continue_line()
    assert %{seq: 2, via: "recovery", stop_reason: "end_turn"} = Records.last_turn(seat.id)

    assert Repo.reload!(seat).council_answer_text == "ok"

    # Also verify legacy transcript-history fallback when council_answer_text is nil.
    legacy_seats = fn -> Enum.map(seats(cid), &%{&1 | council_answer_text: nil}) end
    history = [%{role: :user, text: continuation}] ++ stored("Recovered answer.")
    interrupted = [%{role: :compaction}] ++ stored("Interrupted progress.")
    put_env(FakeHarness, history: interrupted ++ history)
    summary = Helpers.council_words(legacy_seats.())
    assert summary =~ "Recovered answer."
    refute summary =~ "Interrupted progress."

    halfway = for message <- stored("Halfway words."), do: Map.put(message, :stopped, true)
    put_env(FakeHarness, history: history ++ halfway)
    summary = Helpers.council_words(legacy_seats.())
    assert summary =~ "Recovered answer."
    refute summary =~ "Halfway words."

    now = DateTime.utc_now()

    core = Core.new(id: seat.id, kind: :helper, last_turn: 2)
    active = persist_inputs(seat, core, [{:event, {:turn_started, %{by: :owner}}, now}])
    follow_up = [%{role: :user, text: "Later"}] ++ stored("Unrelated reply.")
    put_env(FakeHarness, history: history ++ follow_up)
    assert Helpers.council_words(legacy_seats.()) =~ "Recovered answer."

    put_env(FakeHarness, history: history ++ history)
    assert Helpers.council_words(legacy_seats.()) =~ "could not read the answer back"

    persist_inputs(seat, active, [
      {:event, answer_delta(), DateTime.add(now, 1)},
      {:event, {:turn_done, %{stop: :end_turn}}, DateTime.add(now, 1)}
    ])

    for prior <- [[], [%{role: :user, text: "First"}] ++ stored("Partial.")] do
      put_env(FakeHarness, history: prior ++ history ++ follow_up)
      summary = Helpers.council_words(legacy_seats.())
      assert summary =~ "Recovered answer."
      refute summary =~ "Unrelated reply."
      refute summary =~ "Partial."
    end
  end

  @tag spec: "ontic.helpers.council_one_message"
  @tag spec: "ontic.runtime.session.req.inbox_survives_restart"
  @tag spec: "ontic.runtime.session.req.crash_isolated"
  test "a live turn insert failure keeps the steer and the watcher settles the failed seat",
       ctx do
    failed_steer(ctx, "!hang", &Runtime.stop_turn/1)
  end

  @tag spec: "ontic.helpers.answer_returns"
  @tag spec: "ontic.helpers.council_one_message"
  @tag spec: "ontic.runtime.session.req.session_records"
  test "a delayed watcher accepts only the queued turn after both turns finish",
       ctx do
    summary =
      delayed_summary(ctx, "!approval Bash\n!reply Superseded answer.", fn a ->
        :ok = Runtime.send_message(a, "steer", "!reply Queued answer.")
        :ok = Runtime.answer(a, "req-1", :allow)
        await_event(a, {:text_delta, %{text: "Superseded answer."}})
        await_event(a, {:turn_done, %{turn: 1, stop: :end_turn}})
        await_event(a, {:text_delta, %{text: "Queued answer."}})
        await_second_turn(a)
      end)

    assert summary =~ "Queued answer."
    refute summary =~ "Superseded answer."
  end

  @tag spec: "ontic.helpers.council_one_message"
  @tag spec: "ontic.runtime.session.req.side_chat"
  test "a refused queued side chat leaves the council answer intact and releases Quiet", ctx do
    summary =
      delayed_summary(ctx, "!approval Bash\n!reply Original answer.", fn id ->
        :ok = Runtime.send_message(id, "side", "/btw Side question")
        assert [_] = Inbox.waiting(id)
        :ok = Runtime.answer(id, "req-1", :allow)
        await_event(id, {:turn_done, %{turn: 1, stop: :end_turn}})
        assert %{status: :idle, turn_seq: 1} = Runtime.info(id)
        assert Inbox.waiting(id) == []
      end)

    assert summary =~ "Original answer."
    assert eventually(fn -> Ontic.Ops.Quiet.report().quiet end)
  end

  defp await_second_turn(a) do
    await_event(a, {:turn_done, %{turn: 2, stop: :end_turn}})
    assert %{status: :idle, turn: nil, turn_seq: 2} = Runtime.info(a)
  end

  defp delayed_summary(%{seeded: s, log: log}, brief, run) do
    pm = start!(s.pm)

    {:ok, answer} =
      council(pm, %{
        "topic" => "the retry plan",
        "brief" => brief,
        "members" => [%{"harness" => "claude"}, %{"harness" => "codex"}]
      })

    [a, b] = Enum.map(answer.members, & &1.session_id)

    assert eventually(fn ->
             Runtime.info(a).status == :waiting and Runtime.info(b).status == :waiting
           end)

    :ok = Runtime.end_session(b)
    assert eventually(fn -> Repo.get!(Session, b).council_outcome == :ended end)

    [{watcher, _}] = Registry.lookup(Runtime.Registry, Helpers.Watcher.key(a))
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(a))
    :ok = :sys.suspend(watcher)

    try do
      run.(a)
    after
      :ok = :sys.resume(watcher)
    end

    assert eventually(fn -> summaries(log, pm) != [] end)
    assert [summary] = summaries(log, pm)
    summary
  end

  @reject_steer if Application.compile_env(:ontic, :db, :postgres) == :sqlite,
                  do: """
                  CREATE TRIGGER reject_steer BEFORE INSERT ON turns WHEN NEW.seq = 2
                  BEGIN SELECT RAISE(ABORT, 'CHECK constraint failed: reject_steer'); END
                  """,
                  else: """
                  CREATE TEMP TABLE turns (
                    LIKE public.turns INCLUDING ALL,
                    CONSTRAINT reject_steer CHECK (seq <> 2)
                  ) ON COMMIT DROP
                  """

  defp failed_steer(%{seeded: s, log: log}, brief, complete) do
    Repo.query!(@reject_steer, [], write: true)

    pm = start!(s.pm)

    {:ok, answer} =
      council(pm, %{
        "topic" => "the retry plan",
        "brief" => brief,
        "members" => [%{"harness" => "claude"}, %{"harness" => "codex"}]
      })

    [a, b] = Enum.map(answer.members, & &1.session_id)
    assert eventually(fn -> said(log, a) != [] and said(log, b) != [] end)
    :ok = Runtime.send_message(a, "steer", "!reply Queued answer.")
    assert [steer] = Inbox.waiting(a)
    {pid, ref} = monitor!(a)

    ExUnit.CaptureLog.capture_log(fn ->
      :ok = complete.(a)

      assert_receive {:DOWN, ^ref, :process, ^pid,
                      {%Ecto.ConstraintError{constraint: "reject_steer"}, _}},
                     5_000
    end)

    assert [^steer] = Inbox.waiting(a)
    assert %{seq: 1} = Records.last_turn(a)
    assert [_] = said(log, a)
    assert eventually(fn -> Repo.get!(Session, a).council_outcome == :ended end)
    assert %{status: :ended, end_reason: :error} = Repo.get!(Session, a)
    :ok = Runtime.stop_turn(b)
    assert eventually(fn -> summaries(log, pm) != [] end)
    assert [summary] = summaries(log, pm)
    assert summary =~ "0 of 2 answered."
    assert summary =~ "ended without an answer: it hit an error."
    refute summary =~ "Queued answer."
    refute summary =~ "Superseded answer."
  end

  defp replay_steer(%{seeded: s, log: log}, recorded_status, before_boot \\ fn _, _ -> :ok end) do
    pm = start!(s.pm)
    await_event(pm, {:session_started, _})
    cid = Ecto.UUID.generate()
    seat_row!(s, pm, cid, 0, %{status: :ended, end_reason: :crashed, council_outcome: :ended})
    seat = seat_row!(s, pm, cid, 1, %{harness_session_id: "replay", pointer: %{"id" => "replay"}})

    {:ok, steer} =
      Inbox.put(seat.id, %{by: :owner, message_id: "steer", text: "!reply Replayed answer."})

    now = steer.inserted_at

    persist_inputs(seat, Core.new(id: seat.id, kind: :helper), [
      {:event, {:turn_started, %{by: :peer}}, DateTime.add(now, -1)},
      {:event, {:turn_done, %{stop: :cancelled}}, now}
    ])

    # A crash before the idle write leaves the completed turn with running status.
    if recorded_status == :running, do: Records.apply!(seat, {:status, :running, %{}})
    assert %{status: ^recorded_status} = pending = Repo.reload!(seat)
    before_boot.(pending, steer)
    refute Records.open_turn(seat.id)

    launch = fn row ->
      assert [^steer] = Inbox.waiting(row.id)
      Runtime.start_session(row.agent_id, resume: row)
    end

    assert [{seat.id, :resumed}] == Recovery.run([pending], launch)

    assert eventually(fn -> summaries(log, pm) != [] end)
    assert [summary] = summaries(log, pm)
    assert summary =~ "Replayed answer."
    assert [_] = said(log, seat.id)
    assert Inbox.waiting(seat.id) == []
    assert eventually(fn -> is_nil(Runtime.whereis(seat.id)) end)
    assert %{council_outcome: :answered, end_reason: :finished} = Repo.reload!(seat)

    # A later restart has only history and the inbox delivery timestamps.
    assert eventually(fn -> is_nil(Helpers.Watcher.council_answer(seat.id)) end)

    put_env(FakeHarness,
      history:
        [%{role: :user, text: "Brief"}] ++
          stored("Cancelled.") ++ [%{role: :user, text: "Steer"}] ++ stored("Replayed answer.")
    )

    assert Helpers.council_words(seats(cid)) =~ "Replayed answer."
  end

  @tag spec: "ontic.helpers.no_answer"
  @tag spec: "ontic.helpers.restart_ends_helper"
  test "later timeouts and crashes preserve the original council outcomes", %{seeded: s, log: log} do
    pm = start!(s.pm)
    await_event(pm, {:session_started, _})
    cid = Ecto.UUID.generate()
    failed = seat_row!(s, pm, cid, 0, %{})
    cancelled = seat_row!(s, pm, cid, 1, %{})
    last = seat_row!(s, pm, cid, 2, %{pointer: %{"id" => "last"}})

    record_turn(
      failed,
      [{:notice, %{text: "Failed", severity: :error}}, {:turn_done, %{stop: :end_turn}}]
    )

    record_turn(cancelled, [{:turn_done, %{stop: :cancelled}}])

    for {seat, reason} <- [{failed, :idle}, {cancelled, :crashed}] do
      assert :settled = Helpers.settle_completed(Repo.reload!(seat))
      Records.end_row!(seat, reason, DateTime.utc_now())
    end

    put_env(FakeHarness, history: stored("Before the crash."))
    record_turn(last, [answer_delta(), {:turn_done, %{stop: :end_turn}}])
    Records.end_row!(last, :crashed, DateTime.utc_now())
    assert :settled = Helpers.settle_completed(Repo.reload!(last))
    assert eventually(fn -> summaries(log, pm) != [] end)
    assert [summary] = summaries(log, pm)
    assert summary =~ "its turn ended with an error"
    assert summary =~ "its turn was stopped"
    assert summary =~ "Before the crash."
    refute summary =~ "it crashed"
    refute summary =~ "it sat idle"
    assert %{council_outcome: :answered, end_reason: :crashed} = Repo.reload!(last)
  end

  defp answer_delta, do: {:text_delta, %{message_id: "answer", text: "Answer."}}

  defp follow_up(seat) do
    core = Core.new(id: seat.id, kind: :helper, last_turn: 1)
    now = DateTime.utc_now()

    persist_inputs(seat, core, [
      {:event, {:turn_started, %{by: :owner}}, now},
      {:event, answer_delta(), now},
      {:event, {:turn_done, %{stop: :end_turn}}, now}
    ])
  end

  # Persist the core's real effects but interrupt before the watcher settles the seat.
  defp record_turn(seat, events) do
    core = Core.new(id: seat.id, kind: :helper)

    inputs =
      for event <- [{:turn_started, %{by: :peer}} | events],
          do: {:event, event, DateTime.utc_now()}

    persist_inputs(seat, core, inputs)
  end

  defp persist_inputs(seat, core, inputs) do
    Enum.reduce(inputs, core, fn input, state ->
      {next, effects} = Core.handle(state, input)
      for {:record, record} <- effects, do: Records.apply!(seat, record)
      next
    end)
  end

  @tag spec: ["ontic.helpers.council_refusals", "ontic.helpers.soft_limit"]
  test "the most members and the most helpers are the owner's settings", %{seeded: s} do
    pm = start!(s.pm)

    args = %{
      "topic" => "t",
      "brief" => "!hang",
      "members" => List.duplicate(%{"harness" => "claude"}, 3)
    }

    assert {:ok, _} = Ontic.Settings.put_limits(:owner, %{"council_max" => 2}, 0)
    assert {:error, "members must name 2 to 2 agents."} = council(pm, args)

    assert {:ok, _} =
             Ontic.Settings.put_limits(:owner, %{"council_max" => 3, "helper_max" => 2}, 1)

    assert {:error, "A session can run at most 2 helpers." <> _} = council(pm, args)

    assert {:ok, _} = Ontic.Settings.put_limits(:owner, %{"helper_max" => 3}, 2)
    assert {:ok, answer} = council(pm, args)
    assert length(seats(answer.council_id)) == 3
  end

  @tag spec: "ontic.helpers.council_refusals"
  test "a bad member, a domain refusal, a secret in the topic or too few members write nothing",
       %{seeded: s} do
    pm = start!(s.pm)
    two = [%{"harness" => "claude"}, %{"harness" => "codex"}]

    assert {:error, "members must name 2 to 20 agents."} =
             council(pm, %{"topic" => "t", "brief" => "Check.", "members" => [hd(two)]})

    assert {:error, "Member 2: Codex has no model gpt-9." <> _} =
             council(pm, %{
               "topic" => "t",
               "brief" => "Check.",
               "members" => [hd(two), %{"harness" => "codex", "model" => "gpt-9"}]
             })

    %{project: env, agent: env_pm} = env_pm!()
    {:ok, _} = Agents.update(:owner, env_pm, %{tools: ["helpers.*"]}, env_pm.version)
    personal = start!(Agents.get(env_pm.id))

    assert {:error, refusal} =
             council(personal, %{
               "topic" => "t",
               "brief" => "Check.",
               "members" => [
                 %{"harness" => "claude", "profile" => "personal"},
                 %{"harness" => "claude", "profile" => "work"}
               ]
             })

    assert refusal =~ "Member 2: #{env.name} is personal and Claude work is a work login"

    use_secrets(impl: Ontic.FoundSecrets)

    assert {:error, "The topic looks like it holds a secret. Leave it out."} =
             council(pm, %{"topic" => "ghp_abc", "brief" => "Check.", "members" => two})

    assert {:error, "Member 1: The role looks like it holds a secret. Leave it out."} =
             council(pm, %{
               "topic" => "t",
               "brief" => "Check.",
               "members" => [Map.put(hd(two), "role", "ghp_x"), %{"harness" => "codex"}]
             })

    assert helpers(pm) == [] and helpers(personal) == []
  end

  @tag spec: "ontic.helpers.soft_limit"
  @tag spec: "ontic.helpers.council"
  test "a six-seat council is admitted without a soft-limit hold and applies to a fresh session",
       %{seeded: s} do
    pm = start!(s.pm)

    args = %{
      "topic" => "Review",
      "brief" => "!hang",
      "members" => List.duplicate(%{"harness" => "claude"}, 6)
    }

    assert {:ok, %{members: members}} = council(pm, args)
    assert length(members) == 6
    assert Enum.all?(members, &is_binary(&1.session_id))
    assert length(helpers(pm)) == 6

    {:ok, %{agent: other_agent}} =
      Agents.create(:owner, %{
        slug: "council-fresh-#{System.unique_integer([:positive])}",
        name: "Council Fresh PM",
        kind: :chat,
        project_id: s.triage.id,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask,
        tools: ["helpers.*"]
      })

    other = start!(other_agent)

    assert {:ok, %{members: fresh}} =
             Helpers.council(Repo.get!(Session, other), %{
               topic: "Review",
               brief: "!hang",
               members: args["members"]
             })

    assert length(fresh) == 6
    assert Enum.all?(fresh, &is_binary(&1.session_id))
  end

  @tag spec: "ontic.helpers.settle"
  test "council cleanup releases delivery before waiting for a manually settling seat", %{
    seeded: s,
    log: log
  } do
    pm = start!(s.pm)
    ctx = Ontic.ToolsHelpers.ctx(Repo.get!(Session, pm))
    cid = Ecto.UUID.generate()
    seat = seat_row!(s, pm, cid, 0, %{status: :idle, council_outcome: :answered})

    last =
      seat_row!(s, pm, cid, 1, %{
        status: :ended,
        end_reason: :finished,
        ended_at: DateTime.utc_now()
      })

    {:ok, _} = Registry.register(Runtime.Registry, {:council_answer, seat.id}, %{text: "First."})

    delivery =
      Runtime.with_launch_lock({:session, seat.id}, fn ->
        task =
          Task.async(fn -> Helpers.finish_council_member(cid, last.id, {:ended, :finished}) end)

        assert_receive :council_delivered, 5_000
        lock = {{Helpers, :council, cid}, self()}
        assert :global.set_lock(lock, [node()], 0)
        :global.del_lock(lock, [node()])
        assert {:ok, %{status: "ended"}} = Helpers.settle(ctx, seat.id)
        task
      end)

    assert :ok = Task.await(delivery)
    assert Repo.reload!(seat).end_reason == :finished
    assert eventually(fn -> summaries(log, pm) != [] end)
    assert [summary] = summaries(log, pm)
    assert summary =~ "First."
  end
end
