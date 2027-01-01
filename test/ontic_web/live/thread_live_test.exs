defmodule OnticWeb.ThreadLiveTest do
  # Threads on the fake harness. async: false: the fake harness, the harness
  # modules and the session limits are app env, and session processes share
  # the sandbox.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Ecto.Query
  import ExUnit.CaptureLog, only: [with_log: 1]
  import Phoenix.LiveViewTest

  import Ontic.RuntimeCase,
    only: [
      await_status: 2,
      await_event: 2,
      eventually: 2,
      env_pm!: 0,
      env_slug: 0,
      kill!: 1
    ]

  alias Ontic.{Agents, FakeHarness, Holds, Ledger, Repo, Runtime}
  alias Ontic.Harness.Models.Catalog
  alias Ontic.Agents.Presence
  alias Ontic.Ontology.{Fact, Ref}
  alias Ontic.Runtime.Gate
  alias Ontic.Sessions.{Session, Turn}

  alias OnticWeb.{
    HookSource,
    Nav,
    ObjectComponents,
    ThreadComponents,
    ThreadLive
  }

  alias OnticWeb.ThreadLive.{Entries, Thread}
  alias OnticWeb.UxqTurn

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    seeded = Ontic.ToolsHelpers.seed!()
    fake = FakeHarness.setup()

    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

    %{s: seeded, log: fake.log}
  end

  @tag spec: "ontic.web.shell.req.usage_pace"
  test "Inspector Usage hides idle secondary limits and keeps idle defaults", %{conn: conn} do
    file = Path.expand("../../fixtures/claude/usage_secondary.json", __DIR__)
    bin = Path.expand("../../support/bin/agent-usage", __DIR__)

    Ontic.TestEnv.put(Ontic.Usage, bin: bin, env: [{"FAKE_AGENT_USAGE_OUT", file}])

    view = page(conn, ~p"/chat/triage-pm")
    render_async(view, 5_000)
    render_click(view, "toggle_inspector")
    view |> element("#inspector-tabs-usage") |> render_click()
    view |> element("#usage-domain-all") |> render_click()

    profile = "#thread-inspector #profile-claude-cGVyc29uYWw"
    assert has_element?(view, profile, "5h · Idle")
    assert has_element?(view, profile, "Third-party · 7d 31%")
    refute has_element?(view, profile, "Third-party · 5h")
    assert has_element?(view, profile, "$12 left")
    refute has_element?(view, profile, ~r/sonnet|opus|oauth apps|cowork|omelette|on-demand/i)

    idle = "#thread-inspector #profile-antigravity-ZGVmYXVsdA"
    assert has_element?(view, idle <> " > p", "Idle")
    refute has_element?(view, idle <> " [data-state]")
  end

  @tag spec: "ontic.web.threads.req.evidence_fold"
  @tag spec: "ontic.ontology.req.turn_truth"
  test "the reply opens counts for brief, reads, citations and later changes", %{conn: conn, s: s} do
    fact = decision!(s.triage, "Poller")

    id = start!(s.pm)
    await_event(id, {:session_started, _})
    view = page(conn, ~p"/chat/triage-pm")
    say(view, "!reply Active [[#{fact.ref}]]", "receipt")
    await_event(id, {:turn_done, _})
    wait_for(view, "[data-citation-receipt]", "1 fact cited (1 decision)")
    view |> element("[data-activity-row]") |> render_click()
    assert receipt_counts(view) == ["1", "0", "1", "0"]
    {:ok, _} = Ontic.Ontology.correct(:owner, fact.id, %{value: "Paused"})

    notice =
      {:ledger_changed,
       %{change_id: Ecto.UUID.generate(), tables: ["facts"], project_ids: [s.triage.id]}}

    Phoenix.PubSub.broadcast(Ontic.PubSub, "project:#{s.triage.id}", notice)
    wait_for(view, "#citation-receipt h3", "1 fact cited (1 decision) · 1 changed since")
    assert receipt_counts(view) == ["1", "0", "1", "1"]

    assert has_element?(
             view,
             "[data-citation-receipt]",
             "1 fact cited (1 decision) · 1 changed since"
           )

    assert has_element?(view, "#citation-context:not([open]) summary", "How the agent knew")

    assert has_element?(
             view,
             "#cited-#{fact.ref}[href='/projects/triage?fact=#{fact.ref}']",
             "Changed to Paused"
           )

    assert has_element?(view, "#citation-context [data-retained]", "0")

    assert :ok = Runtime.end_session(id)
    await_status(id, :ended)
    turn = Repo.get_by!(Turn, session_id: id, seq: 1)

    FakeHarness.put_env(FakeHarness, history: poller_history(turn, fact))

    stored = page(conn, ~p"/chat/triage-pm")
    assert has_element?(stored, "#entry-msg-answer", "Active")

    assert has_element?(
             stored,
             "[data-citation-receipt]",
             "1 fact cited (1 decision) · 1 changed since"
           )

    stored |> element("[data-activity-row]") |> render_click()

    assert receipt_counts(stored) == ["1", "0", "1", "1"]

    # Two weeks on, only what it cited is kept.
    Repo.update!(
      Ecto.Changeset.change(turn, inserted_at: DateTime.add(turn.inserted_at, -15, :day))
    )

    old = page(conn, ~p"/chat/triage-pm")
    old |> element("[data-activity-row]") |> render_click()

    assert has_element?(
             old,
             "#citation-receipt h3",
             "1 fact cited (1 decision) · 1 changed since"
           )

    assert has_element?(old, "#cited-#{fact.ref}", "Changed to Paused")

    assert has_element?(
             old,
             "#citation-cited-only",
             "Facts it did not cite are kept for 14 days."
           )

    refute has_element?(old, "#citation-context")
  end

  @tag spec: "ontic.web.threads.req.async_history"
  @tag spec: "ontic.web.threads.req.earlier_history"
  @tag spec: "ontic.web.threads.req.evidence_fold"
  test "history and earlier reads apply receipts under the focus at completion", %{
    conn: conn,
    s: s
  } do
    fact = decision!(s.triage, "Poller")
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    :ok = Runtime.send_message(id, "question", "!reply Active [[#{fact.ref}]]")
    await_event(id, {:turn_done, _})
    await_status(id, :idle)
    :ok = Runtime.end_session(id)
    await_status(id, :ended)
    turn = Repo.get_by!(Turn, session_id: id, seq: 1)
    key = {id, 1}
    assert %{^key => %{cited: 1}} = Ontic.Turns.Evidence.receipts([key], :all)
    assert Ontic.Turns.Evidence.receipts([key], :personal) == %{}

    history = poller_history(turn, fact)

    later =
      for i <- 1..10, role <- [:user, :assistant] do
        %{
          message_id: "later-#{i}-#{role}",
          role: role,
          text: "Later",
          tools: [],
          at: DateTime.to_iso8601(DateTime.add(turn.ended_at, i * 60))
        }
      end

    parent = self()

    for {load, messages} <- [history: history, earlier: history ++ later] do
      view =
        if load == :earlier do
          FakeHarness.put_env(FakeHarness, history: messages)
          page(conn, ~p"/chat/triage-pm")
        end

      FakeHarness.put_env(FakeHarness,
        history: fn ->
          send(parent, {:reading, self()})

          receive do
            :continue -> messages
          after
            5_000 -> exit(:timeout)
          end
        end
      )

      view =
        if view do
          view |> element("#show-earlier") |> render_click()
          view
        else
          {:ok, view, _} = live(conn, ~p"/chat/triage-pm")
          view
        end

      assert_receive {:reading, reader}, 2_000
      assert :sys.get_state(view.pid).socket.assigns.domain_focus == :all
      send(view.pid, {:domain_focus_changed, :personal})
      assert :sys.get_state(view.pid).socket.assigns.domain_focus == :personal
      send(reader, :continue)
      settle(view)
      runs = :sys.get_state(view.pid).socket.assigns.runs
      assert [%{receipt: nil}] = for({_, %{turn_key: ^key} = run} <- runs, do: run)
    end
  end

  defp poller_history(turn, fact) do
    [
      %{
        message_id: "question",
        role: :user,
        text: "Poller?",
        tools: [],
        at: DateTime.to_iso8601(turn.started_at)
      },
      %{
        message_id: "answer",
        role: :assistant,
        text: "Active [[#{fact.ref}]]",
        tools: [],
        at: DateTime.to_iso8601(turn.ended_at)
      }
    ]
  end

  # The sandbox sends no change notice. Publish the actual change by hand.
  defp broadcast_change(fun) do
    {{:ok, _}, [change]} = Ledger.collect(fun)
    broadcast_notice(change)
  end

  defp broadcast_notice(change) do
    notice = Ledger.notice(change.id)

    Ontic.Ledger.Listener.publish(notice)
    notice
  end

  defp decision!(project, name) do
    {:ok, node} =
      Ontic.Ontology.create_node(:owner, %{
        kind: :decision,
        name: name,
        project_id: project.id
      })

    {:ok, %{fact: fact}} =
      Ontic.Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "status",
        value: "Active",
        project_id: project.id,
        valid_from: DateTime.utc_now()
      })

    fact
  end

  defp assert_hidden_write(view, id, name, ref, first_call) do
    assert has_element?(view, "#evidence-drawer-title")
    refute has_element?(view, "#call-detail-body")
    refute has_element?(view, "#evidence-drawer", name)
    refute has_element?(view, "#evidence-drawer", ref)

    render_patch(view, "/chat/triage-pm?call=#{id}&evidence=run-#{first_call}")
    render_async(view)
    assert has_element?(view, "#evidence-drawer-title")
    refute has_element?(view, "#call-detail-asked")
    refute has_element?(view, "#call-detail-raw")
    refute has_element?(view, "#evidence-drawer", name)
    refute has_element?(view, "#evidence-drawer", ref)
  end

  @tag spec: "ontic.web.threads.req.call_detail"
  test "a replacement needs both domains and a cut write cannot prove its domain", %{
    conn: conn,
    s: s
  } do
    {:ok, home} = Ontic.Projects.create(:owner, %{name: "Garden", domain: :personal})
    premise = decision!(home, "Private premise")
    {:ok, work} = Ontic.Projects.create(:owner, %{name: "Poller", domain: :work})

    {:ok, %{fact: old}} =
      Ontic.Ontology.assert(:owner, %{
        subject_id: s.triage.node_id,
        predicate: "relates_to",
        object_id: home.node_id
      })

    id = start!(s.pm, harness: :codex, profile: "team", model: "gpt-5.2")
    await_event(id, {:session_started, _})
    ctx = Ontic.Tools.Context.for_session(Repo.get!(Session, id))
    input = %{"fact" => old.ref, "object_id" => work.node_id}

    assert {:ok, %{fact: new, replaced: previous} = result} =
             Ontic.Tools.call(ctx, "ontology.replace", input)

    assert previous.ref == old.ref

    replay =
      replay!([
        %{
          event: "tool_started",
          call_id: "swap",
          name: "mcp__ontic__ontology_replace",
          input: input
        },
        %{
          event: "tool_updated",
          call_id: "swap",
          status: "completed",
          output: Jason.encode!(result)
        },
        %{
          event: "tool_started",
          call_id: "cut",
          name: "mcp__ontic__ontology_assert",
          input: %{"subject_name" => "Private input", "derived_from" => [premise.ref]}
        },
        %{
          event: "tool_updated",
          call_id: "cut",
          status: "completed",
          output: Jason.encode!(%{fact: %{ref: old.ref, value: String.duplicate("x", 65536)}})
        }
      ])

    view = page(conn, ~p"/chat/triage-pm")
    say(view, "!replay #{replay}\n!reply Updated", "replace")
    await_event(id, {:turn_done, _})
    await_status(id, :idle)
    assert %{truncated?: true} = Ontic.Runtime.Session.call_detail(id, "cut")
    wait_for(view, "[data-activity-row]", "1 fact")
    view |> element("[data-activity-row]") |> render_click()

    for {call, focus} <- [{"swap", :work}, {"swap", :personal}, {"cut", :work}] do
      url = "/chat/triage-pm?call=#{call}&evidence=run-swap"
      render_patch(view, url)
      render_async(view)
      assert has_element?(view, "#call-detail-asked")

      if call == "swap" do
        assert has_element?(view, "#call-detail-raw", old.ref)
        assert has_element?(view, "#call-detail-raw", new.ref)
      else
        assert has_element?(view, "#call-detail-asked", "Private input")
      end

      OnticWeb.DomainFocus.set(focus)
      wait_for(view, "#evidence-drawer-title")
      refute has_element?(view, "#call-detail-body")
      refute has_element?(view, "#evidence-drawer", old.ref)
      refute has_element?(view, "#evidence-drawer", "Private input")

      if focus == :work do
        assert has_element?(view, "[data-activity-row]", "1 fact")
        assert has_element?(view, "#evidence-fact-#{new.ref}")
      end

      render_patch(view, url)
      render_async(view)
      refute has_element?(view, "#call-detail-body")
      refute has_element?(view, "#call-detail-raw")
      OnticWeb.DomainFocus.set(:all)
      wait_for(view, "#evidence-work #call-swap")
    end

    # All permits a cut result only while every known input is visible.
    view |> element("#evidence-work #call-cut") |> render_click()
    wait_for(view, "#call-detail-asked", premise.ref)
    retraction = broadcast_change(fn -> Ontic.Ontology.retract(:owner, premise.id) end)
    wait_for(view, "#evidence-drawer-title")
    assert_hidden_write(view, "cut", "Private input", premise.ref, "swap")
    refute has_element?(view, "#evidence-work #call-cut")
    broadcast_change(fn -> Ontic.Ontology.undo(:owner, retraction.change_id) end)
    wait_for(view, "#evidence-work #call-cut")
  end

  defp receipt_counts(view) do
    receipt = LazyHTML.query(doc(view), "#citation-receipt")

    for selector <- ["[data-brief]", "[data-read]", "#cited-facts [data-chip]", "[data-changed]"] do
      nodes = LazyHTML.query(receipt, selector)

      if selector in ["[data-brief]", "[data-read]"],
        do: LazyHTML.text(nodes),
        else: to_string(Enum.count(nodes))
    end
  end

  @tag spec: "ontic.ontology.req.turn_truth"
  @tag spec: "ontic.runtime.session.req.queue_and_stop"
  test "a queued reply at the shared timestamp keeps the completed turn's receipt", %{
    conn: conn,
    s: s
  } do
    fact = decision!(s.triage, "Poller")
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    :ok = Runtime.send_message(id, "first", "!reply Active [[#{fact.ref}]]")
    await_event(id, {:turn_done, _})
    :ok = Runtime.end_session(id)
    await_status(id, :ended)
    first = Repo.get_by!(Turn, session_id: id, seq: 1)

    # Keep sub-millisecond digits even on hosts with a coarse clock.
    boundary = %{DateTime.add(first.ended_at, 1) | microsecond: {123_456, 6}}

    Repo.update!(Ecto.Changeset.change(first, ended_at: boundary))

    Repo.insert!(%Turn{
      session_id: id,
      seq: 2,
      by: :owner,
      project_id: s.triage.id,
      started_at: boundary,
      ended_at: DateTime.add(boundary, 1)
    })

    Ontic.Turns.Evidence.record(id, 2, :brief, [Ontic.Context.TruthSet.pin(fact, "decision")])

    for stamp <- [boundary, DateTime.truncate(boundary, :millisecond)] do
      FakeHarness.put_env(FakeHarness,
        history: [
          %{
            message_id: "p1",
            role: :user,
            text: "First?",
            tools: [],
            at: DateTime.to_iso8601(first.started_at)
          },
          %{
            message_id: "a1",
            role: :assistant,
            text: "Active [[#{fact.ref}]]",
            tools: [],
            at: DateTime.to_iso8601(stamp)
          },
          %{
            message_id: "p2",
            role: :user,
            text: "Next?",
            tools: [],
            at: DateTime.to_iso8601(stamp)
          },
          %{
            message_id: "a2",
            role: :assistant,
            text: "Second",
            tools: [],
            turn_seq: 2,
            at: DateTime.to_iso8601(stamp)
          }
        ]
      )

      view = page(conn, ~p"/chat/triage-pm")

      assert has_element?(
               view,
               "#entry-run-m-a1 [data-citation-receipt]",
               "1 fact cited (1 decision)"
             )

      refute has_element?(view, "#entry-run-m-a2 [data-citation-receipt]")
    end
  end

  @tag spec: "ontic.web.threads.req.evidence_fold"
  test "messages do not wait for the receipts of rows that already stand", %{conn: conn, s: s} do
    fact = decision!(s.triage, "Poller")
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    :ok = Runtime.end_session(id)
    await_status(id, :ended)
    at = DateTime.utc_now()

    history =
      for {seq, tools} <- [{41, [%{name: "Bash", call_id: "c1", input: %{}}]}, {42, []}] do
        Repo.insert!(%Turn{
          session_id: id,
          seq: seq,
          by: :owner,
          project_id: s.triage.id,
          started_at: DateTime.add(at, seq),
          ended_at: DateTime.add(at, seq),
          cited_refs: [fact.ref]
        })

        pin = Ontic.Context.TruthSet.pin(fact, "decision")
        Ontic.Turns.Evidence.record(id, seq, :brief, [pin])
        stamp = at |> DateTime.add(seq) |> DateTime.to_iso8601()

        [
          %{message_id: "p#{seq}", role: :user, text: "Ask #{seq}", tools: [], at: stamp},
          %{
            message_id: "a#{seq}",
            role: :assistant,
            text: "Answer #{seq}",
            tools: tools,
            turn_seq: seq,
            at: stamp
          }
        ]
      end

    FakeHarness.put_env(FakeHarness, history: List.flatten(history))

    # Holds the read of turn 41's receipt until the test lets it go.
    test = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:ontic, :repo, :query],
      fn _, _, %{query: sql, params: params}, _ ->
        if sql =~ "turn_truth_refs" and id_in?(params, id) and 41 in List.flatten(params) do
          send(test, {:held, self()})

          receive do
            :go -> :ok
          after
            10_000 -> :ok
          end
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    assert_receive {:held, reader}
    wait_for(view, "#entries", "Answer 41")

    # The row stands without its receipt. A turn with no row has its receipt at once.
    assert has_element?(view, "#entry-run-c1 [data-activity-row]")
    refute has_element?(view, "#entry-run-c1 [data-citation-receipt]")
    assert has_element?(view, "#entry-run-m-a42 [data-citation-receipt]", "1 fact cited")

    send(reader, :go)
    wait_for(view, "#entry-run-c1 [data-citation-receipt]", "1 fact cited (1 decision)")
  end

  @tag spec: "ontic.web.threads.req.evidence_fold"
  test "a late receipt brings no row back that the page dropped", %{conn: conn, s: s} do
    fact = decision!(s.triage, "Poller")
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    :ok = Runtime.end_session(id)
    await_status(id, :ended)
    at = DateTime.utc_now()

    Repo.insert!(%Turn{
      session_id: id,
      seq: 41,
      by: :owner,
      project_id: s.triage.id,
      started_at: at,
      ended_at: at,
      cited_refs: [fact.ref]
    })

    Ontic.Turns.Evidence.record(id, 41, :brief, [Ontic.Context.TruthSet.pin(fact, "decision")])

    said =
      &%{message_id: &1, role: :assistant, text: "Said #{&1}", tools: &2, turn_seq: 41, at: &3}

    stamp = DateTime.to_iso8601(at)
    later = at |> DateTime.add(60) |> DateTime.to_iso8601()

    FakeHarness.put_env(FakeHarness,
      history:
        [
          %{message_id: "p1", role: :user, text: "Ask", tools: [], at: stamp},
          said.("a1", [%{name: "Bash", call_id: "c1", input: %{}}], stamp),
          %{message_id: "p2", role: :user, text: "Go on", tools: [], at: later}
        ] ++
          for(
            n <- 1..130,
            do: "b#{n}" |> said.([], later) |> Map.delete(:turn_seq)
          )
    )

    view = page(conn, ~p"/chat/triage-pm")
    run = fn -> :sys.get_state(view.pid).socket.assigns.runs["run-c1"] end
    wait(fn -> match?(%{receipt: %{cited: 1}}, run.()) end)

    refute has_element?(view, "#entry-run-c1")
    assert has_element?(view, "#entries", "Said b130")
  end

  defp id_in?(params, id),
    do: id in List.flatten(params) or Ecto.UUID.dump!(id) in List.flatten(params)

  @tag spec: "ontic.web.threads.req.notices_together"
  test "notices that ran as one turn show one by one, live, after a reload and in Find", %{
    conn: conn,
    s: s,
    log: log
  } do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    view = page(conn, ~p"/chat/triage-pm")
    say(view, "!hang", "from-owner")
    await_event(id, {:turn_started, _})

    for {ref, n} <- [{"kelp", 1}, {"moss", 2}] do
      from = %{session_id: Ecto.UUID.generate(), via: "workers.notify"}
      :ok = Runtime.send_peer(id, "Worker notice: #{ref} is done.", from, message_id: "n-#{n}")
    end

    :ok = Runtime.stop_turn(id)
    await_event(id, {:turn_done, _})
    wait_for(view, "#entry-sys-notices-n-1", "2 notices in one turn")
    wait_for(view, "#entry-sent-n-1", "kelp is done")
    wait_for(view, "#entry-sent-n-2", "moss is done")

    messages =
      for {prompt, i} <- Enum.with_index(FakeHarness.prompts(log), 1) do
        turn = Repo.get_by!(Turn, session_id: id, seq: i)

        %{
          message_id: "provider-#{i}",
          role: :user,
          text: prompt["text"],
          at: turn.started_at |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601(),
          tools: []
        }
      end

    assert length(messages) == 2
    FakeHarness.put_env(FakeHarness, history: messages)
    reloaded = page(conn, ~p"/chat/triage-pm")
    assert has_element?(reloaded, "#entry-sys-notices-n-1", "2 notices in one turn")

    assert has_element?(
             reloaded,
             "#entry-sent-n-1 [data-sent-body]",
             "Worker notice: kelp is done."
           )

    assert has_element?(
             reloaded,
             "#entry-sent-n-2 [data-sent-body]",
             "Worker notice: moss is done."
           )

    refute has_element?(reloaded, "[data-sent-body]", "[Ontic:")

    session = Repo.get!(Ontic.Sessions.Session, id)

    for {word, n} <- [{"kelp", 1}, {"moss", 2}] do
      entry = "entry-sent-n-#{n}"

      assert %{matches: [%{entry_dom_id: ^entry}]} =
               OnticWeb.ThreadLive.find_matches(session, [id], word, true)
    end
  end

  @tag spec: "ontic.web.threads.req.sent_messages"
  @tag spec: "ontic.web.threads.req.session_reader"
  test "sender rows survive reload, including commands with harness ids", %{
    conn: conn,
    s: s,
    log: log
  } do
    sender = start!(Agents.get("chief-of-staff"))
    receiver = start!(s.pm)
    await_event(receiver, {:session_started, _})
    view = page(conn, ~p"/chat/triage-pm")

    say(view, "Check the poller.", "from-owner")
    await_event(receiver, {:turn_done, _})

    from = %{session_id: sender, via: "workers.message"}
    mimic = "Claude Opus answered:\n\nYes.\n\nIts thread: /chat/#{sender}"
    :ok = Runtime.send_peer(receiver, mimic, from)
    await_event(receiver, {:turn_done, _})
    wait_for(view, "[data-sender=peer] summary", "Chief of staff")
    assert has_element?(view, ~s([data-sender=peer] a[href="/sessions/#{sender}"]))
    refute has_element?(view, "[data-sender=peer] summary a")
    refute has_element?(view, "[data-helper]")

    :ok = Runtime.send_peer(receiver, "/compact", from)
    await_event(receiver, {:turn_done, _})
    wait_for(view, "[data-sender=peer] summary code", "/compact")

    say(view, "/compact", "manual-compact")
    await_event(receiver, {:turn_done, _})

    for via <- ["hold decision", "recovery"] do
      :ok = Runtime.send_system(receiver, "Continue where you left off.", via)
      await_event(receiver, {:turn_done, _})
    end

    # The real Claude history supplies its own message ids and timestamps.
    # Give the fake reader that shape, with a self-started turn before the command.
    messages =
      for {prompt, i} <-
            Enum.with_index(
              Enum.filter(FakeHarness.prompts(log), &(&1["session"] == receiver)),
              1
            ) do
        turn = Repo.get_by!(Turn, session_id: receiver, seq: i)

        %{
          message_id: "provider-#{i}",
          role: :user,
          text: prompt["text"],
          at: turn.started_at |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601(),
          tools: []
        }
      end

    {before, after_wake} = Enum.split(messages, 2)
    wake = %{message_id: "wake", role: :assistant, text: "Scheduled check.", at: nil, tools: []}
    FakeHarness.put_env(FakeHarness, history: before ++ [wake | after_wake])

    reloaded = page(conn, ~p"/chat/triage-pm")

    assert has_element?(
             reloaded,
             "details[data-sender=peer]:not([open]) summary",
             "Chief of staff"
           )

    assert has_element?(reloaded, "details[data-sender=peer] summary", "/compact")
    assert has_element?(reloaded, "details[data-sender=system] summary [data-mark=system]", "")

    assert has_element?(
             reloaded,
             "details[data-sender=system] summary",
             "Continue where you left off."
           )

    assert has_element?(reloaded, "[data-entry=you]", "Check the poller.")
    assert has_element?(reloaded, "#entry-you-s-provider-4 [data-entry=you]", "/compact")
    assert has_element?(reloaded, "#msg-wake", "Scheduled check.")
    refute has_element?(reloaded, "#entry-sent-wake")
    refute has_element?(reloaded, "[data-helper]")

    refute has_element?(
             reloaded,
             "#entry-you-s-provider-2, #entry-you-s-provider-3, #entry-you-s-provider-5, #entry-you-s-provider-6"
           )

    reader = page(conn, ~p"/sessions/#{receiver}")
    render_async(reader)
    assert has_element?(reader, "#t-2 [data-who=pick]", "Chief of staff")
    assert has_element?(reader, "#t-2 p.text-body", "Claude Opus answered:")
    refute has_element?(reader, "#t-2", "[Ontic:")
    assert has_element?(reader, "#t-3 [data-who=pick]", "Chief of staff")
    assert has_element?(reader, "#t-3 p.font-mono", "/compact")
    assert has_element?(reader, "#t-4 [data-who=person]", "You")
    assert has_element?(reader, "#t-6 [data-who=system]", "Ontic")
    assert has_element?(reader, "#t-6 p.text-body", "Continue where you left off.")
    refute has_element?(reader, "#t-6", "[Ontic: recovery]")

    later =
      for i <- 1..10 do
        %{message_id: "later-#{i}", role: :user, text: "Later prompt #{i}", at: nil, tools: []}
      end

    FakeHarness.put_env(FakeHarness, history: before ++ [wake | after_wake] ++ later)
    paged = page(conn, ~p"/chat/triage-pm")
    refute has_element?(paged, "details[data-sender=peer] summary", "/compact")

    paged |> element("#show-earlier") |> render_click()

    wait_for(paged, "details[data-sender=peer] summary code", "/compact")
  end

  ## Helpers

  defp start!(agent, opts \\ []) do
    {:ok, id} = Runtime.start_session(agent, Keyword.merge([kind: :chat], opts))
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    id
  end

  # What the traced page sent its browser since the last look. A trace can come later than an
  # answer of the page itself.
  defp sent_diffs(pid) do
    ref = :erlang.trace_delivered(pid)
    assert_receive {:trace_delivered, ^pid, ^ref}, 5_000
    drain_diffs(pid)
  end

  defp drain_diffs(pid) do
    receive do
      {:trace, ^pid, :send, %Phoenix.Socket.Message{event: "diff"} = message, _to} ->
        {:socket_push, :text, wire} = Phoenix.Socket.V2.JSONSerializer.encode!(message)
        [IO.iodata_to_binary(wire) | drain_diffs(pid)]
    after
      0 -> []
    end
  end

  defp page(conn, path) do
    {:ok, view, _html} = live(conn, path)
    wait(fn -> :sys.get_state(view.pid).socket.assigns[:loading_history] == nil end)
    view
  end

  defp say(view, text, mid),
    do:
      view |> element("#composer") |> render_hook("send", %{"text" => text, "message_id" => mid})

  defp wait(fun, ms \\ 5_000), do: assert(eventually(fun, ms))

  # The retry list runs agent-usage once per harness, a process spawn each,
  # which can outlast render_async's 100 ms default on a busy host.
  defp settle(view), do: render_async(view, 2_000)

  defp wait_for(view, selector, text \\ nil),
    do: wait(fn -> has_element?(view, selector, text) end)

  defp replay!(events) do
    path = Path.join(Ontic.TestTmp.dir!("replay"), "events.jsonl")
    File.write!(path, Enum.map_join(events, "", &(Jason.encode!(&1) <> "\n")))
    path
  end

  defp prompts(log), do: FakeHarness.prompts(log)
  defp starts(log), do: FakeHarness.starts(log)
  defp entries(log, type), do: FakeHarness.entries(log, type)
  defp count(schema), do: Repo.aggregate(schema, :count)

  defp ids(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#entries > [id]")
    |> LazyHTML.attribute("id")
  end

  @tag spec: "ontic.web.threads.req.reply_blocks"
  @tag spec: "ontic.web.threads.req.evidence_fold"
  @tag spec: "ontic.web.threads.req.prose_references"
  test "releases send only the tail and message completion keeps the prose in place", %{
    conn: conn,
    s: s
  } do
    session = start!(s.pm)
    await_event(session, {:session_started, _})
    view = page(conn, ~p"/chat/triage-pm")
    pid = view.pid
    assert :erlang.trace(pid, true, [:send, {:tracer, self()}]) == 1
    OnticWeb.ThreadCost.attach()
    _ = OnticWeb.ThreadCost.take(pid)

    at = ~U[2026-12-07 12:00:00Z]
    seq = :sys.get_state(pid).socket.assigns.state.seq

    event = fn n, event ->
      send(pid, {:session, session, {:event, %{seq: seq + n, at: at, event: event}}})
      _ = :sys.get_state(pid)
      # A further piece reaches its component in a message of its own.
      _ = :sys.get_state(pid)
    end

    delta = fn n, id, text -> event.(n, {:text_delta, %{message_id: id, text: text}}) end

    diff = fn -> pid |> sent_diffs() |> Enum.join() end

    prefix =
      Enum.map_join(1..12, fn n ->
        "Paragraph #{n}. " <> String.duplicate("word ", 90) <> "\n\n"
      end)

    delta.(1, "first", prefix)
    assert byte_size(diff.()) > byte_size(prefix)
    assert %{markdown: %{calls: 1}} = OnticWeb.ThreadCost.take(pid)

    delta.(
      2,
      "first",
      "Read `lib/ontic_web/markdown.ex` and `0f3a1db6-709b-4f83-aa7f-74ab55f29c21`. Check `opts[:id]`."
    )

    wire = diff.()
    refute wire =~ "Paragraph 1."
    assert byte_size(wire) < 1_400
    assert %{markdown: %{calls: 1, bytes: bytes}} = OnticWeb.ThreadCost.take(pid)
    assert bytes < byte_size(prefix)
    assert has_element?(view, "#msg-first-b1 > p", "Paragraph 2.")
    assert has_element?(view, "#msg-first-b11 > p", "Paragraph 12.")

    delta.(
      3,
      "first",
      "\n\n## Evidence\n- `lib/example.ex:12` - Where it changed\n\nShould I open a PR?"
    )

    wire = diff.()
    refute wire =~ "Paragraph 1."
    assert byte_size(wire) < 1_400
    assert wire =~ "Should I open a PR?"
    refute wire =~ "Where it changed"

    # The test's page forgets a stream's rows after its next answer, so it shows what the
    # pieces brought once the end draws the row again. Browsers keep them (wave30_live_reply.js).
    event.(4, {:message_done, %{message_id: "first"}})
    refute diff.() =~ "Paragraph 1."
    selector = "#msg-first-b12"

    assert has_element?(
             view,
             selector <> " button[aria-controls=thread-reference]",
             "markdown.ex"
           )

    assert has_element?(
             view,
             selector <> " button[aria-controls=thread-reference]",
             "0f3a…9c21"
           )

    assert has_element?(view, "#thread-reference[data-follow]")
    refute has_element?(view, "#msg-first-text h2", "Evidence")
    refute has_element?(view, "#msg-first-text li", "Where it changed")
    assert has_element?(view, "#msg-first-text p", "Should I open a PR?")

    event.(
      5,
      {:tool_started, %{call_id: "between", name: "Bash", input: %{"command" => "mix test"}}}
    )

    delta.(6, "second", "The checks passed.")
    event.(7, {:turn_done, %{}})

    assert Enum.take(ids(view), -3) == [
             "entry-msg-first",
             "entry-msg-second",
             "entry-run-between"
           ]

    assert has_element?(view, "#run-between-evidence", "Evidence · 1 ref · 1 command")
    refute has_element?(view, "#msg-second-source")
    render_hook(view, "copy_reply", %{"id" => "run-between"})
    assert_reply view, %{text: "The checks passed."}
  end

  @tag spec: "ontic.harness.acp.req.history_from_store"
  test "a Claude turn that ends with no reply keeps its page, and only a stopped reply leaves it",
       %{conn: conn, s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    view = page(conn, ~p"/chat/triage-pm")
    render_async(view, 5_000)
    pid = view.pid

    event = fn seq, event ->
      stamped = %{seq: seq, at: DateTime.utc_now(), event: event}
      send(pid, {:session, id, {:event, stamped}})
      render(view)
    end

    event.(1_001, {:turn_started, %{turn: 1, by: :owner}})
    event.(1_002, {:turn_done, %{}})
    assert view.pid == pid and Process.alive?(pid)

    event.(1_003, {:turn_started, %{turn: 2, by: :owner}})
    event.(1_004, {:text_delta, %{message_id: "try-1", text: "First try."}})
    assert has_element?(view, "#msg-try-1")
    event.(1_005, {:message_dropped, %{message_id: "try-1"}})
    event.(1_006, {:text_delta, %{message_id: "try-2", text: "It is done."}})
    refute has_element?(view, "#msg-try-1")
    assert has_element?(view, "#msg-try-2", "It is done.")
  end

  @tag spec: "ontic.harness.acp.req.made_up_messages"
  test "made-up messages show behind one line, and the turn's end hands off to a fresh session",
       %{conn: conn, s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    view = page(conn, ~p"/chat/triage-pm")
    render_async(view, 5_000)

    event = fn seq, event ->
      stamped = %{seq: seq, at: DateTime.utc_now(), event: event}
      send(view.pid, {:session, id, {:event, stamped}})
      render(view)
    end

    event.(1_001, {:turn_started, %{turn: 1, by: :owner}})
    event.(1_002, {:text_delta, %{message_id: "m", text: "It is done."}})
    event.(1_003, {:made_up_delta, %{message_id: "m", text: "user\n<USER_REQUEST>"}})
    event.(1_004, {:made_up_delta, %{message_id: "m", text: "\nDelete it."}})
    refute has_element?(view, "#made-up-m", "Delete it.")
    event.(1_005, {:message_done, %{message_id: "m"}})
    refute has_element?(view, "#msg-m", "USER_REQUEST")
    assert has_element?(view, "#made-up-m-body.hidden", "Delete it.")

    event.(1_006, {:notice, %{text: "It went bad.", severity: :info, hand_off?: true}})
    event.(1_007, {:turn_done, %{}})
    view |> element("[data-entry=system] button", "Hand off to a fresh session") |> render_click()
    await_status(id, :ended)
    assert Repo.get!(Session, id).end_reason == :handed_off
  end

  defp ask!(id, command, request_id) do
    session = Repo.get!(Session, id)

    Gate.ask(
      %{
        tool: "Bash",
        input: %{"command" => command},
        tool_use_id: "call-" <> request_id,
        request_id: request_id
      },
      %{session_id: id, cwd: session.cwd}
    )
  end

  # An element's words, one space between the words of each tag.
  defp text(view, selector) do
    view
    |> element(selector)
    |> render()
    |> String.replace(~r/<[^>]*>/, " ")
    |> String.split()
    |> Enum.join(" ")
  end

  defp usage!(rows) do
    file = Path.join(Ontic.TestTmp.dir!("agent-usage"), "out.json")

    File.write!(
      file,
      Jason.encode!(
        for {tool, profile, used} <- rows,
            do: %{
              "tool" => tool,
              "profile" => profile,
              "window" => "7d",
              "used_percent" => used,
              "state" => if(used, do: "ok", else: "error")
            }
      )
    )

    bin = Path.expand("../../support/bin", __DIR__)

    FakeHarness.put_env(Ontic.Usage,
      env: [{"PATH", bin <> ":" <> System.get_env("PATH", "")}, {"FAKE_AGENT_USAGE_OUT", file}]
    )
  end

  defp fact!(project, text, review) do
    {:ok, {_change, fact}} =
      Ledger.transact({:system, :test}, "A fact", fn _change ->
        {:ok,
         Repo.insert!(%Fact{
           ref: Ref.generate(),
           subject_id: project.node_id,
           predicate: "note",
           value: text,
           value_text: text,
           object_key: "value:" <> text,
           project_id: project.id,
           status: :current,
           review: review
         })}
      end)

    fact
  end

  ## Home and one socket

  @tag spec: "ontic.web.threads.req.since_card_before_session"
  @tag spec: "ontic.web.threads.scenario.ten_threads_start_nothing"
  @tag spec: "ontic.web.threads.scenario.chief_waits_for_intent"
  test "opening threads starts nothing until the first send, Home and the chief's included", %{
    conn: conn,
    s: s,
    log: log
  } do
    env_pm!()
    html = conn |> get(~p"/") |> html_response(200)
    assert html =~ ~s(id="home")

    view = page(conn, ~p"/")

    for path <-
          Stream.cycle([~p"/chat/triage-pm", ~p"/", ~p"/chat/chief-of-staff"]) |> Enum.take(9),
        do: render_patch(view, path)

    render_async(view)
    assert starts(log) == []
    assert Repo.all(from x in Session, where: x.agent_id == ^s.chief.id) == []

    # The first send in the chief's chat starts its session with that message.
    say(view, "Morning", "m-chief-first")
    render_async(view)
    wait(fn -> Enum.any?(prompts(log), &(&1["id"] == "m-chief-first")) end)

    assert [%{kind: :chat}] = Repo.all(from x in Session, where: x.agent_id == ^s.chief.id)
    assert length(starts(log)) == 1
  end

  @tag spec: "ontic.web.threads.req.one_socket"
  @tag spec: "ontic.web.threads.scenario.patch_between_threads"
  test "a thread row patches on the same socket, and the thread it left adds nothing", %{
    conn: conn,
    s: s
  } do
    chief = start!(s.chief)
    pm = start!(s.pm)
    await_event(chief, {:session_started, _})
    await_event(pm, {:session_started, _})

    view = page(conn, ~p"/")
    pid = view.pid
    wait_for(view, "#thread-row-triage-pm")

    view |> element("#thread-row-triage-pm") |> render_click()
    assert_patch(view, ~p"/chat/triage-pm")
    assert view.pid == pid
    assert has_element?(view, "#thread-header h1", "Triage PM")
    assert has_element?(view, "#thread-row-triage-pm[aria-current=page]")

    :ok = Runtime.send_message(chief, "m-morning", "!reply Morning")
    await_event(chief, {:turn_done, _})
    _ = render(view)
    refute render(view) =~ "Morning"

    view |> element("#nav-home") |> render_click()
    assert_patch(view, ~p"/")
    assert view.pid == pid
    assert has_element?(view, "#home")
  end

  ## Entries, chips and the composer

  @tag spec: "ontic.web.threads.req.window_history"
  @tag spec: "ontic.web.threads.req.earlier_history"
  @tag spec: "ontic.web.threads.req.prompt_preview"
  @tag spec: "ontic.web.threads.scenario.read_earlier_turns"
  test "an ended thread opens at its latest turns and prepends full older turns", %{
    conn: conn,
    s: s
  } do
    stored = OnticWeb.ThreadCost.turns(21)
    long = String.duplicate("é", 2_200) <> "End of the long prompt."

    stored =
      Enum.map(stored, fn
        %{message_id: "b21-" <> _, role: :user} = m -> %{m | text: long}
        m -> m
      end)

    FakeHarness.put_env(FakeHarness, history: stored)
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    assert :ok = Runtime.end_session(id)
    await_status(id, :ended)

    view = page(conn, ~p"/chat/triage-pm")
    assert has_element?(view, "#show-earlier")
    assert has_element?(view, "#entries [data-entry=you]")
    refute has_element?(view, "#since-card")
    refute has_element?(view, "#entries [id^=entry-you-s-b11-]")
    assert has_element?(view, "#entries [id^=entry-you-s-b12-]")
    refute has_element?(view, "#entries [data-entry=you]", "End of the long prompt.")
    view |> element("#entries [id^=you-s-b21-][id$=-show]", "Show all") |> render_click()
    assert has_element?(view, "#entries [data-entry=you]", "End of the long prompt.")

    view |> element("#show-earlier") |> render_click()
    settle(view)
    assert has_element?(view, "#entries [id^=entry-you-s-b2-]")
    assert has_element?(view, "#entries [id^=entry-day-][id*=-p]")
    assert length(Enum.filter(ids(view), &String.starts_with?(&1, "entry-day-"))) == 1
    refute has_element?(view, "#entries [id^=entry-you-s-b1-]")

    view |> element("#show-earlier") |> render_click()
    settle(view)
    assert has_element?(view, "#entries [id^=entry-you-s-b1-]")
    refute has_element?(view, "#show-earlier")
    assert ids(view) == Enum.uniq(ids(view))
    assert length(Enum.filter(ids(view), &String.starts_with?(&1, "entry-day-"))) == 1
    prompts = Enum.filter(ids(view), &String.starts_with?(&1, "entry-you-s-"))
    assert length(prompts) == 21
    assert hd(prompts) =~ "entry-you-s-b1-"
    assert List.last(prompts) =~ "entry-you-s-b21-"
  end

  @tag spec: "ontic.web.threads.req.async_history"
  @tag spec: "ontic.web.threads.req.earlier_history"
  test "history and earlier pages offer Diagnose and can be retried", %{conn: conn, s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    assert :ok = Runtime.end_session(id)
    await_status(id, :ended)

    FakeHarness.put_env(FakeHarness, history: fn -> exit(:read_failed) end)
    view = page(conn, ~p"/chat/triage-pm")
    assert has_element?(view, "#history-failure-diagnose", "Ask Operator")

    stored = OnticWeb.ThreadCost.turns(21)
    FakeHarness.put_env(FakeHarness, history: stored)
    view |> element("#retry-history") |> render_click()
    settle(view)
    refute has_element?(view, "#history-failure")
    assert has_element?(view, "#show-earlier")

    test_pid = self()

    FakeHarness.put_env(FakeHarness,
      history: fn ->
        send(test_pid, {:reading_earlier, self()})

        receive do
          :fail_earlier -> exit(:read_failed)
        after
          5_000 -> exit(:timeout)
        end
      end
    )

    view |> element("#show-earlier") |> render_click()
    assert_receive {:reading_earlier, reader}, 2_000
    assert has_element?(view, ~s(#show-earlier[aria-busy="true"][disabled] [data-spinner]))
    send(reader, :fail_earlier)
    settle(view)
    assert has_element?(view, "#earlier-failure-diagnose", "Ask Operator")
    assert has_element?(view, "#entries [id^=entry-you-s-b12-]")

    FakeHarness.put_env(FakeHarness, history: stored)
    view |> element("#retry-earlier") |> render_click()
    settle(view)
    refute has_element?(view, "#earlier-failure")
    assert has_element?(view, "#entries [id^=entry-you-s-b2-]")
  end

  @tag spec: "ontic.web.threads.req.entries_and_chips"
  @tag spec: "ontic.web.threads.scenario.streamed_answer_with_chips"
  test "text streams in before the turn ends, and markers become dashed and solid chips", %{
    conn: conn,
    s: s
  } do
    confirmed = fact!(s.triage, "Zuri owns the poller", :confirmed)
    unreviewed = fact!(s.triage, "The poller runs every 60 seconds", :unreviewed)

    first =
      replay!([
        %{
          event: "text_delta",
          message_id: "m-ans",
          text: "The poller runs every 60 seconds [[#{unreviewed.ref}]]"
        }
      ])

    second =
      replay!([
        %{
          event: "text_delta",
          message_id: "m-ans",
          text: " and Zuri owns it [[#{confirmed.ref}]]"
        },
        %{event: "message_done", message_id: "m-ans"}
      ])

    id = start!(s.pm)
    await_event(id, {:session_started, _})
    view = page(conn, ~p"/chat/triage-pm")

    say(
      view,
      "Where does the poller stand?\n!tool Bash ls\n!tool_done one\n!replay #{first}\n!approval Bash\n!replay #{second}",
      "m-ask"
    )

    await_event(id, {:approval_requested, _})

    wait(fn -> render(view) =~ "The poller runs every 60 seconds" end)
    refute render(view) =~ "turn_done"
    # While the turn runs its calls stay off the page; the work row says
    # what the agent does now.
    refute has_element?(view, "#call-call-1")
    # The page hears of the ask, its call and the wait in separate messages.
    wait_for(view, "#work-row-text", "Waiting on you")

    assert has_element?(
             view,
             "#entry-msg-m-ans a[data-chip=unreviewed][href='/projects/triage?fact=#{unreviewed.ref}']"
           )

    refute has_element?(view, "#entry-msg-m-ans [data-chip=solid]")

    :ok = Runtime.answer(id, "req-1", :allow)
    await_event(id, {:turn_done, _})

    wait_for(
      view,
      "#entry-msg-m-ans a[data-chip=solid][href='/projects/triage?fact=#{confirmed.ref}']"
    )

    assert has_element?(view, "#entry-msg-m-ans a[data-chip=unreviewed]")
    assert has_element?(view, "#entry-msg-m-ans", "and Zuri owns it")
    refute render(view) =~ "[[f-"
    # The turn's run comes out under the reply, as one row.
    wait_for(view, "#entry-run-call-1 #run-call-1-evidence", "Evidence · 1 command")
    assert has_element?(view, "#msg-m-ans-head #msg-m-ans-copy[aria-label='Copy reply']")
    refute has_element?(view, "#work-row")
  end

  @tag spec: "ontic.web.threads.req.chips_follow_facts"
  @tag spec: "ontic.web.threads.scenario.fact_review_turns_chip_solid"
  test "a fact reviewed anywhere turns its chip in prose solid with no reload, and an ack draws nothing",
       %{conn: conn, s: s} do
    fact = fact!(s.triage, "The poller runs every 60 seconds", :unreviewed)
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    view = page(conn, ~p"/chat/triage-pm")
    say(view, "!reply The poller runs every 60 seconds [[#{fact.ref}]]", "m-cite")
    await_event(id, {:turn_done, _})
    chip = "a[data-chip][href='/projects/triage?fact=#{fact.ref}']"
    wait_for(view, "#entries #{chip}[data-chip=unreviewed]")

    OnticWeb.ThreadCost.attach()
    _ = OnticWeb.ThreadCost.take(view.pid)

    # An attention ack reaches the page on attention and draws nothing.
    notice = fn change, tables ->
      {:ledger_changed, %{change_id: change, tables: tables, project_ids: []}}
    end

    Phoenix.PubSub.broadcast(Ontic.PubSub, "attention", notice.(901, ["attention_acks"]))
    _ = render(view)
    assert OnticWeb.ThreadCost.take(view.pid).inserts == %{}

    # Both topics announce the same review. Only the citing message and
    # its receipt draw again, once each.
    {:ok, _} =
      Ledger.transact({:system, :test}, "A review", fn _change ->
        {:ok, Repo.update!(Ecto.Changeset.change(fact, review: :confirmed))}
      end)

    review = {:ledger_changed, %{change_id: 902, tables: ["facts"], project_ids: [s.triage.id]}}
    Phoenix.PubSub.broadcast(Ontic.PubSub, "project:#{s.triage.id}", review)
    Phoenix.PubSub.broadcast(Ontic.PubSub, "attention", review)
    _ = render(view)

    assert has_element?(view, "#entries #{chip}[data-chip=solid]")
    assert has_element?(view, "[data-citation-receipt]", "1 changed since")
    assert OnticWeb.ThreadCost.take(view.pid).inserts == %{agent: 1, run: 1}
  end

  @tag spec: "ontic.web.threads.req.composer_keys_and_draft"
  @tag spec: "ontic.web.threads.req.message_once"
  @tag spec: "ontic.web.threads.scenario.double_submit_once"
  test "a submit repeated with the same message id lands once on every page", %{
    conn: conn,
    s: s,
    log: log
  } do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    desk = page(conn, ~p"/chat/triage-pm")
    phone = page(conn, ~p"/chat/triage-pm")

    say(phone, "Status of ATL-412?", "m-01")
    assert_push_event(phone, "composer:sent", %{message_id: "m-01"})
    await_event(id, {:turn_done, _})

    # The composer sends nothing for an empty or blank draft.
    say(phone, "   \n ", "m-blank")
    refute_push_event(phone, "composer:sent", %{message_id: "m-blank"})

    # Storage now holds the prompt under the harness's own id, as Claude's
    # does, so the reconnected page shows it from there.
    FakeHarness.put_env(FakeHarness,
      history: [
        %{message_id: "u-01", role: :user, text: "Status of ATL-412?", tools: [], at: nil}
      ]
    )

    reconnected = page(conn, ~p"/chat/triage-pm")
    refute reconnected.pid == phone.pid
    say(reconnected, "Status of ATL-412?", "m-01")
    assert_push_event(reconnected, "composer:sent", %{message_id: "m-01"})

    you = fn view -> Enum.filter(ids(view), &String.starts_with?(&1, "entry-you-")) end
    assert you.(desk) == ["entry-you-m-01"]
    assert you.(reconnected) == ["entry-you-s-u-01"]

    assert [%{"id" => "m-01"}] = Enum.filter(prompts(log), &(&1["id"] in ["m-01", "m-blank"]))
  end

  @tag spec: "ontic.web.threads.req.one_session_every_device"
  @tag spec: "ontic.web.threads.scenario.phone_and_desk_share_session"
  test "the phone and the desk show the same entries, and both reach the one session", %{
    conn: conn,
    s: s,
    log: log
  } do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    before = count(Session)
    desk = page(conn, ~p"/chat/triage-pm")
    phone = page(conn, ~p"/chat/triage-pm")

    say(desk, "Summarize ATL-412\n!reply ATL-412 is waiting on Zuri.", "m-desk")
    await_event(id, {:turn_done, _})
    say(phone, "And ATL-415?", "m-phone")
    await_event(id, {:turn_done, _})

    wait(fn -> ids(desk) == ids(phone) end)
    assert "entry-you-m-desk" in ids(desk) and "entry-you-m-phone" in ids(desk)
    assert has_element?(phone, "#entries", "ATL-412 is waiting on Zuri.")
    assert Enum.map(prompts(log), & &1["session"]) |> Enum.uniq() == [id]
    assert count(Session) == before
  end

  ## Starting a session

  @tag spec: "ontic.web.threads.req.since_card_before_session"
  @tag spec: "ontic.web.threads.scenario.since_card_without_session"
  @tag spec: "ontic.runtime.session.req.since_list"
  @tag spec: "ontic.web.threads.req.history_across_sessions"
  @tag spec: "ontic.web.threads.scenario.no_earlier_session"
  @tag spec: "ontic.web.threads.scenario.composer_typing_starts_nothing"
  test "opening a thread renders the since card from records and starts nothing", %{
    conn: conn,
    s: s,
    log: log
  } do
    visit = DateTime.utc_now() |> DateTime.add(-1, :hour)

    last =
      Ontic.ToolsHelpers.session!(s.pm, %{
        status: :ended,
        end_reason: :idle,
        ended_at: visit,
        last_visit_at: visit
      })

    fact!(s.triage, "Decision one", :unreviewed)
    fact!(s.triage, "Decision two", :unreviewed)

    Ontic.ToolsHelpers.session!(s.worker, %{
      kind: :worker,
      project_id: s.triage.id,
      ticket_ref: "bw-7q2",
      status: :ended,
      end_reason: :finished,
      ended_at: DateTime.utc_now()
    })

    counts = {count(Session), count(Ontic.Sessions.McpToken)}
    view = page(conn, ~p"/chat/triage-pm")

    items = ThreadComponents.since_items(Ontic.Context.since(s.pm, DateTime.utc_now(), :work))
    assert items != []

    for item <- items, do: assert(has_element?(view, "#since-card ##{item.id}", item.text))
    assert has_element?(view, "#since-card #since-worker-bw-7q2", "bw-7q2 finished")

    assert has_element?(
             view,
             "#since-last-session[href='/sessions/#{last.id}'] svg[data-harness=#{last.harness}]"
           )

    assert has_element?(view, "#since-fold")
    assert {count(Session), count(Ontic.Sessions.McpToken)} == counts
    assert starts(log) == []
  end

  describe "thread visibility" do
    setup %{conn: conn, s: s} do
      id = start!(s.pm)
      await_event(id, {:session_started, _})
      view = page(conn, ~p"/chat/triage-pm")
      assert has_element?(view, "#thread-seen[hidden][phx-hook$=Seen]")
      %{session_id: id, view: view}
    end

    @tag spec: "ontic.web.threads.req.seen_while_visible"
    test "output while hidden leaves the last visible visit in place", %{
      session_id: id,
      view: view
    } do
      started = DateTime.utc_now()
      visibility(view, false)
      hidden_at = DateTime.utc_now()
      visibility(view, true)
      stream_and_leave(view, id)

      visit = Repo.get!(Session, id).last_visit_at
      assert DateTime.compare(visit, started) in [:eq, :gt]
      assert DateTime.compare(visit, hidden_at) in [:eq, :lt]
    end

    @tag spec: "ontic.web.threads.req.seen_while_visible"
    test "an unread thread in view is read while the first turn of its session runs", %{
      session_id: id,
      view: view,
      s: s
    } do
      visibility(view, false)
      say(view, "Look into it\n!hang", "m-first-turn")
      wait(fn -> Repo.get_by(Turn, session_id: id) != nil end)
      assert 1 = Ontic.Sessions.mark_unread(s.pm)

      send(view.pid, {:thread_changed, {:chat, "triage-pm"}})
      wait(fn -> Repo.get!(Session, id).unread_mark_at == nil end)
      assert has_element?(view, "#entries", "Look into it")
    end

    defp visibility(view, hidden),
      do: view |> element("#thread-seen") |> render_hook("visibility", %{"hidden" => hidden})

    defp stream_and_leave(view, id) do
      :ok =
        Runtime.send_message(id, "m-visibility", "!reply Output after the visibility changed.")

      await_event(id, {:turn_done, _})
      wait_for(view, "#entries [id^=entry-msg-]", "Output after the visibility changed.")
      render_patch(view, ~p"/")
    end
  end

  @tag spec: "ontic.web.threads.req.first_message_starts_session"
  @tag spec: "ontic.web.threads.scenario.first_message_starts_session"
  test "a first message starts the session itself, once per thread",
       %{conn: conn, log: log} do
    before = count(Session)
    view = page(conn, ~p"/chat/triage-pm")
    html = say(view, "What did Zuri want from the last meeting?", "m-first")
    starting = html |> LazyHTML.from_fragment() |> LazyHTML.query("#starting") |> LazyHTML.text()
    assert starting =~ ~r/Starting a session on\s+Claude/
    assert_push_event(view, "composer:sent", %{message_id: "m-first"})

    wait(fn -> Enum.any?(prompts(log), &(&1["id"] == "m-first")) end)
    assert [%{"text" => text}] = prompts(log)
    assert text =~ "What did Zuri want from the last meeting?"
    assert count(Session) == before + 1
    wait(fn -> not has_element?(view, "#starting") end)

    %{agent: env} = env_pm!()
    env_view = page(conn, ~p"/chat/#{env_slug()}")
    say(env_view, "Plan the week", "m-plan")
    render_async(env_view)

    wait(fn -> Enum.any?(prompts(log), &(&1["id"] == "m-plan")) end)
    env_starts = Enum.filter(starts(log), &(Repo.get!(Session, &1["session"]).agent_id == env.id))
    assert length(env_starts) == 1
  end

  @tag spec: "ontic.web.threads.req.first_message_starts_session"
  @tag spec: "ontic.web.threads.scenario.refusal_keeps_text"
  test "a refused start says why and keeps the text", %{conn: conn, log: log} do
    %{agent: env} = env_pm!()
    {:ok, _} = Agents.update(:owner, env, %{profile: "k3"}, env.version)
    {:ok, _} = Ontic.Domains.set_profile_disabled(:owner, {:claude, "k3"}, true)

    before = count(Session)
    view = page(conn, ~p"/chat/#{env_slug()}")
    say(view, "Plan the next step", "m-refused")
    render_async(view)

    # The start runs async, so its refusal lands after the send's reply.
    wait_for(view, "#composer-error", "Claude k3 is disabled. Enable it in Settings")
    refute_push_event(view, "composer:sent", %{message_id: "m-refused"})
    assert count(Session) == before
    assert starts(log) == []
  end

  ## Per-thread state

  @tag spec: "ontic.web.threads.req.per_thread_state"
  @tag spec: "ontic.web.threads.scenario.killed_session_leaves_page"
  @tag spec: "ontic.web.threads.scenario.late_start_sends_to_its_thread"
  @tag spec: "ontic.web.threads.scenario.stale_topic_message_dropped"
  test "a session process that dies mid-call closes its run, stops the call and offers Diagnose",
       %{conn: conn, s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    view = page(conn, ~p"/chat/triage-pm")
    say(view, "!tool Bash mix test\n!hang", "m-hang")

    wait(fn ->
      match?(%{calls: [_ | _]}, Entries.open_run(:sys.get_state(view.pid).socket.assigns.state))
    end)

    render_patch(view, "/chat/triage-pm?call=call-1")
    assert has_element?(view, "#call-detail-caption", "Running")
    assert has_element?(view, "#work-row .o-live-dot")

    pid = Runtime.whereis(id)
    lost = "#failure-sys-lost-#{id}"

    {_, log} =
      with_log(fn ->
        kill!(pid)
        wait_for(view, lost <> "-message", "The session stopped")
      end)

    assert has_element?(view, lost <> "-message", "Your next message starts a new one.")
    assert has_element?(view, lost <> "-diagnose[phx-click=diagnose]", "Ask Operator")

    # Diagnose's brief carries the page's words; the exit reason goes to the log.
    [token] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(lost <> "-diagnose")
      |> LazyHTML.attribute("phx-value-failure")

    assert {:ok, brief} = OnticWeb.Live.Diagnose.verify(token)
    assert brief.what == "Triage PM's session that stopped on its own"

    assert brief.error =~
             ~r/^The session stopped at \d+:\d\d\x{A0}[AP]M\. Your next message starts a new one\.$/u

    refute brief.error =~ "killed"
    assert log =~ "session #{id} stopped with no end recorded: :killed"
    assert has_element?(view, "#call-detail-caption", "Stopped")
    assert has_element?(view, "#entries a[id$=-evidence]", "1 command")
    refute has_element?(view, "#work-row")
    refute has_element?(view, "#thread-state[data-presence=working]")
  end

  @tag spec: "ontic.web.threads.req.honest_connection"
  @tag spec: "ontic.web.threads.req.composer_keys_and_draft"
  test "offline, every control on the thread that sends an event carries the mark app.css dims, and the composer waits for html's data-offline",
       %{conn: conn, s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    view = page(conn, ~p"/chat/triage-pm")

    # The composer's row shows only from html's data-offline, which the
    # Reconnect hook sets past its grace; the row has no spinner.
    assert has_element?(view, "#composer-offline.hidden.offline\\:block")
    refute has_element?(view, "#composer[data-offline]")
    refute has_element?(view, "#composer-offline [data-spinner]")

    assert has_element?(
             view,
             "#composer-offline",
             "No connection. What you send goes out when it is back."
           )

    say(view, "!hang", "m-hang")
    wait_for(view, ~s(#composer[data-running="true"] #composer-stop))

    for selector <- [
          "#composer-stop[phx-click=stop]",
          "#thread-info[phx-click*=info]",
          "#permission-switch[phx-click=pick_permission]",
          "#composer-model-picker-menu [role=menuitemradio][phx-click*=pick_model]",
          "#composer-effort-picker-menu [role=menuitemradio][phx-click*=pick_effort]"
        ] do
      assert has_element?(view, selector <> "[data-control]"), selector
    end
  end

  ## Mid-turn messages, Stop and End session

  @tag spec: "ontic.web.threads.req.queued_mid_turn"
  @tag spec: "ontic.web.threads.scenario.message_mid_turn_queues"
  @tag spec: "ontic.web.shell.req.plain_copy"
  test "messages sent mid-turn read what happens next on every page and go at the turn's end, in order",
       %{
         conn: conn,
         s: s,
         log: log
       } do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    :ok = Runtime.send_message(id, "m-3", "!approval Bash")
    await_event(id, {:approval_requested, _})
    desk = page(conn, ~p"/chat/triage-pm")
    phone = page(conn, ~p"/chat/triage-pm")

    say(desk, "Also check Jira", "m-jira")
    say(desk, "And the bw board", "m-bw")

    for view <- [desk, phone], mid <- ["m-jira", "m-bw"] do
      wait_for(view, "#entry-you-#{mid} [data-queued]", "Read after this turn")
      assert has_element?(view, "#send-now-#{mid}")
    end

    assert Enum.map(prompts(log), & &1["id"]) == ["m-3"]

    :ok = Runtime.answer(id, "req-1", :allow)
    wait(fn -> Enum.map(prompts(log), & &1["id"]) == ["m-3", "m-jira", "m-bw"] end)

    for view <- [desk, phone], mid <- ["m-jira", "m-bw"] do
      wait(fn -> not has_element?(view, "#entry-you-#{mid} [data-queued]") end)
    end
  end

  @tag spec: "ontic.web.threads.req.queued_mid_turn"
  test "what a running turn adds stands above the messages that wait for its end",
       %{conn: conn, s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    :ok = Runtime.send_message(id, "m-1", "!tool Bash ls\n!tool_done ok\n!approval Bash")
    await_event(id, {:approval_requested, _})
    view = page(conn, ~p"/chat/triage-pm")

    say(view, "!reply Second\n!approval Bash", "m-2")
    say(view, "!reply Third", "m-3")
    wait_for(view, "#entry-you-m-3 [data-queued]")

    # The first turn ends with no text, only its evidence row.
    view |> element("#composer-stop") |> render_click()
    await_event(id, {:approval_requested, %{request_id: "req-2"}})
    wait(fn -> turn_order(view) == ["run", "you-m-2", "Second", "you-m-3"] end)

    :ok = Runtime.answer(id, "req-2", :allow)
    wait(fn -> turn_order(view) == ["run", "you-m-2", "Second", "you-m-3", "Third"] end)
  end

  @tag spec: "ontic.web.threads.req.queued_mid_turn"
  test "the reply to a message sent ahead of the others stands under that message", %{
    conn: conn,
    s: s
  } do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    :ok = Runtime.send_message(id, "m-1", "!approval Bash")
    await_event(id, {:approval_requested, _})
    view = page(conn, ~p"/chat/triage-pm")

    say(view, "Wait for it", "m-2")
    say(view, "!reply Ahead\n!approval Bash", "m-3")
    wait_for(view, "#send-now-m-3")
    view |> element("#send-now-m-3") |> render_click()
    wait(fn -> turn_order(view) == ["you-m-2", "you-m-3", "Ahead"] end)
    assert has_element?(view, "#entry-you-m-2 [data-queued]")
  end

  @tag spec: "ontic.web.threads.req.queued_mid_turn"
  test "a full page keeps what the running turn adds above the messages that wait", %{
    conn: conn,
    s: s
  } do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    :ok = Runtime.send_message(id, "m-1", "!tool Bash ls\n!tool_done ok\n!approval Bash")
    await_event(id, {:approval_requested, _})
    view = page(conn, ~p"/chat/triage-pm")

    :sys.replace_state(view.pid, fn state ->
      put_in(state.socket.private.stream_limit, 2)
    end)

    say(view, "!approval Bash", "m-2")
    say(view, "Wait for it", "m-3")
    wait(fn -> ids(view) == ["entry-you-m-2", "entry-you-m-3"] end)

    view |> element("#composer-stop") |> render_click()
    await_event(id, {:approval_requested, %{request_id: "req-2"}})
    wait(fn -> not has_element?(view, "#entry-you-m-2 [data-queued]") end)

    assert "run" in turn_order(view)
    assert Enum.take(turn_order(view), -2) == ["you-m-2", "you-m-3"]
    assert ids(view) == shown_ids(view)

    # The next bubble trims the page from the top again.
    say(view, "And this", "m-4")
    wait(fn -> ids(view) == ["entry-you-m-3", "entry-you-m-4"] end)
    assert ids(view) == shown_ids(view)
  end

  defp shown_ids(view),
    do: Enum.map(:sys.get_state(view.pid).socket.private.shown, &("entry-" <> &1))

  # The rows from the first turn's end on: a bubble by its id, a reply by its words, and the
  # evidence row of a turn without text.
  defp turn_order(view) do
    for row <- view |> doc() |> LazyHTML.query("#entries > [data-row]"),
        name = row_name(row),
        do: name
  end

  defp row_name(row) do
    [id] = LazyHTML.attribute(row, "id")

    cond do
      id == "entry-you-m-1" or id =~ "entry-you-s-m-1" -> nil
      id =~ "entry-you-" -> "you-" <> String.slice(id, -3, 3)
      text = Enum.find(~w(Second Third Ahead), &(LazyHTML.text(row) =~ &1)) -> text
      Enum.any?(LazyHTML.query(row, "[data-entry=run]:not([data-bare])")) -> "run"
      true -> nil
    end
  end

  @tag spec: "ontic.web.threads.req.queued_mid_turn"
  @tag spec: "ontic.web.threads.scenario.message_read_mid_turn"
  test "a message the running turn takes says when it was read, on every page and to the agent that sent it",
       %{conn: conn, s: s, log: log} do
    FakeHarness.put_env(FakeHarness, steers: :turn)
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    :ok = Runtime.send_message(id, "m-3", "!approval Bash")
    await_event(id, {:approval_requested, _})
    desk = page(conn, ~p"/chat/triage-pm")
    phone = page(conn, ~p"/chat/triage-pm")

    say(desk, "!hold_steer", "m-held")
    wait_for(phone, "#entry-you-m-held [data-queued]", "Read at the agent's next step")
    say(desk, "/compact", "m-command")
    wait_for(phone, "#entry-you-m-command [data-queued]", "Read after this turn")

    desk |> element("#cancel-queued-m-held") |> render_click()
    wait(fn -> not has_element?(phone, "#entry-you-m-held") end)
    desk |> element("#cancel-queued-m-command") |> render_click()

    say(desk, "Also check Jira", "m-jira")

    for view <- [desk, phone] do
      wait_for(view, "#entry-you-m-jira [data-read]", "Read ")
      refute has_element?(view, "#entry-you-m-jira [data-queued]")
    end

    # The turn went on and the message never became a prompt of its own.
    assert Enum.map(prompts(log), & &1["id"]) == ["m-3"]
    assert %{status: :waiting, turn: 1} = Runtime.info(id)
  end

  @tag spec: "ontic.web.threads.req.queued_mid_turn"
  @tag spec: "ontic.web.threads.scenario.send_now_steers"
  test "Send now stops the turn and sends that message next, ahead of the others", %{
    conn: conn,
    s: s,
    log: log
  } do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    :ok = Runtime.send_message(id, "m-3", "!approval Bash")
    await_event(id, {:approval_requested, _})
    view = page(conn, ~p"/chat/triage-pm")

    say(view, "Also check Jira", "m-jira")
    say(view, "Skip Jira, look at bw\n!approval Bash", "m-skip")
    wait_for(view, "#send-now-m-skip")

    view |> element("#send-now-m-skip") |> render_click()
    wait(fn -> Enum.map(prompts(log), & &1["id"]) == ["m-3", "m-skip"] end)

    assert length(entries(log, "cancel")) == 1

    assert Repo.one(
             from t in Turn, where: t.session_id == ^id and t.seq == 1, select: t.stop_reason
           ) == "cancelled"

    wait(fn -> not has_element?(view, "#entry-you-m-skip [data-queued]") end)
    assert has_element?(view, "#entry-you-m-jira [data-queued]")
    refute has_element?(view, "#entries [id^=entry-sys-stop-]")

    # A plain Stop after Send now gets its line, even though the queued
    # message starts the next turn in the same step.
    await_event(id, {:approval_requested, %{request_id: "req-2"}})
    view |> element("#composer-stop") |> render_click()
    wait(fn -> Enum.map(prompts(log), & &1["id"]) == ["m-3", "m-skip", "m-jira"] end)
    wait_for(view, "#entry-sys-stop-2", "You stopped the turn at")
  end

  @tag spec: "ontic.web.threads.scenario.stop_then_redirect"
  test "a stopped turn gets its line when the next one ends before the page looks", %{
    conn: conn,
    s: s,
    log: log
  } do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    :ok = Runtime.send_message(id, "m-1", "!approval Bash")
    await_event(id, {:approval_requested, _})
    view = page(conn, ~p"/chat/triage-pm")
    say(view, "Also check Jira", "m-2")
    wait_for(view, "#entry-you-m-2 [data-queued]")

    # The page is busy while the stopped turn ends and the waiting message is answered.
    :sys.suspend(view.pid)
    :ok = Runtime.stop_turn(id)
    wait(fn -> Enum.map(prompts(log), & &1["id"]) == ["m-1", "m-2"] end)

    wait(fn ->
      Repo.exists?(
        from t in Turn, where: t.session_id == ^id and t.seq == 2 and not is_nil(t.ended_at)
      )
    end)

    :sys.resume(view.pid)

    wait_for(view, "#entry-sys-stop-1", "You stopped the turn at")
    refute has_element?(view, "#entry-sys-stop-2")
  end

  @tag spec: "ontic.web.threads.req.stop_redirects"
  @tag spec: "ontic.web.threads.scenario.stop_then_redirect"
  test "Stop cancels the turn, the thread says so, and the next message redirects in the same session",
       %{conn: conn, s: s, log: log} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    view = page(conn, ~p"/chat/triage-pm")
    before = count(Session)

    assert has_element?(view, ~s(#composer[data-running="false"] #composer-send))
    assert has_element?(view, ~s(#composer[data-running="false"] #composer-stop))

    say(view, "Read the inbox\n!hang", "m-2")
    wait_for(view, ~s(#composer[data-running="true"] #composer-stop))
    assert has_element?(view, ~s(#composer[data-running="true"] #composer-send))

    view |> element("#composer-stop") |> render_click()
    await_status(id, :idle)

    turn = Repo.one(from t in Turn, where: t.session_id == ^id, order_by: [desc: t.seq], limit: 1)
    assert turn.stop_reason == "cancelled"
    clock = Ontic.Stamp.at(turn.ended_at)

    wait_for(
      view,
      "#entry-sys-stop-#{turn.seq}",
      "You stopped the turn #{clock}. Send a message to redirect it."
    )

    assert has_element?(view, ~s(#composer[data-running="false"] #composer-send))
    assert length(entries(log, "cancel")) == 1

    say(view, "Look at Slack instead", "m-3")
    wait(fn -> Enum.any?(prompts(log), &(&1["id"] == "m-3" and &1["session"] == id)) end)
    assert count(Session) == before
    assert Runtime.lookup({:chat, s.pm.id}) == id
  end

  @tag spec: "ontic.web.threads.req.end_session"
  @tag spec: "ontic.web.threads.scenario.end_session_from_page"
  @tag spec: "ontic.web.threads.req.never_interrupts"
  @tag spec: "ontic.web.threads.scenario.closed_page_keeps_turn"
  test "End session ends it as ended_by_owner, and the next message starts a fresh one", %{
    conn: conn,
    s: s,
    log: log
  } do
    started = start!(s.chief)
    await_event(started, {:session_started, _})
    view = page(conn, ~p"/chat/chief-of-staff")
    wait(fn -> length(starts(log)) == 1 end)
    [%{"session" => id}] = starts(log)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    wait(fn -> :sys.get_state(view.pid).socket.assigns.presence == :idle end)

    view |> element("#thread-info") |> render_click()
    view |> element("#end-session") |> render_click()
    await_status(id, :ended)

    session = Repo.get!(Session, id)
    assert session.end_reason == :ended_by_owner
    clock = Ontic.Stamp.at(session.ended_at)

    wait_for(
      view,
      "#entry-sys-end-#{id}",
      "You ended this session #{clock}. Your next message starts a new one with a handoff from this one."
    )

    refute has_element?(view, "#toast-info")
    refute has_element?(view, "#toasts button", "Undo")

    say(view, "What waits on me?", "m-next")
    wait(fn -> length(starts(log)) == 2 end)
    assert Repo.aggregate(from(x in Session, where: x.agent_id == ^s.chief.id), :count) == 2
  end

  ## Never interrupts, and reattach

  @tag spec: "ontic.web.threads.req.reattach_once"
  @tag spec: "ontic.web.threads.req.entries_and_chips"
  test "the merge keeps one copy of each message and hides every marker's raw text" do
    at = ~U[2026-12-05 09:00:00Z]
    stamp = fn seq, event -> %{seq: seq, at: at, event: event} end

    stored = [
      %{
        message_id: "u-1",
        role: :user,
        text: "<ontic-context>\nbrief\n</ontic-context>\n\nFirst",
        tools: [],
        at: nil
      },
      %{message_id: "msg_01", role: :assistant, text: "One", tools: [], at: nil},
      %{message_id: "u-2", role: :user, text: "Second", tools: [], at: nil},
      %{
        message_id: "msg_02",
        role: :assistant,
        text: "Two",
        tools: [%{call_id: "c-1", name: "Bash", input: %{"command" => "ls"}, output: "a"}],
        at: nil
      }
    ]

    ring = [
      stamp.(7, {:turn_started, %{turn: 2, by: :owner}}),
      stamp.(8, {:text_delta, %{message_id: "msg_02", text: "Two"}}),
      stamp.(9, {:tool_started, %{call_id: "c-1", name: "Bash", kind: :tool, summary: "ls"}}),
      stamp.(10, {:text_delta, %{message_id: "msg_03", text: "Thr"}})
    ]

    {entries, state} = Entries.reattach(stored, ring, 2)

    # The running turn's call waits in the state for its turn's end.
    assert Enum.map(entries, & &1.id) ==
             ~w(you-s-u-1 msg-msg_01 run-m-msg_01 you-s-u-2 msg-msg_02 msg-msg_03)

    assert %{id: "run-c-1"} = Entries.open_run(state)
    assert hd(entries).text == "First"

    {_state, [extended]} =
      Entries.step(state, stamp.(11, {:text_delta, %{message_id: "msg_03", text: "ee"}}))

    assert extended.id == "msg-msg_03" and extended.text == "Three"

    assert {_same, []} =
             Entries.step(state, stamp.(10, {:text_delta, %{message_id: "msg_03", text: "Thr"}}))

    blind =
      Enum.map(ring, fn %{event: {kind, info}} = s ->
        %{s | event: {kind, Map.replace(info, :message_id, nil)}}
      end)

    {entries, _state} = Entries.reattach(stored, blind, 2)
    refute Enum.any?(entries, &(&1.id == "msg-msg_02"))
    assert Enum.count(entries, &(&1.id in ["msg-msg_01", "you-s-u-2"])) == 2

    assert OnticWeb.Markdown.parts("Runs every 60 seconds [[f-3b8n1rd]] and [[f-7k", open: true) ==
             [
               {:html, "<p>Runs every 60 seconds "},
               {:ref, "f-3b8n1rd", 0},
               {:html, " and</p>"}
             ]

    assert Entries.refs("a [[f-3b8n1rd]] b [[f-7k2q9mx]] [[f-3b8n1rd]]") == [
             "f-3b8n1rd",
             "f-7k2q9mx"
           ]
  end

  @tag spec: "ontic.web.threads.req.reattach_once"
  @tag spec: "ontic.web.threads.scenario.reattach_dedupes_by_message_id"
  @tag spec: "ontic.web.threads.scenario.reattach_by_turn_boundary"
  @tag spec: "ontic.web.threads.scenario.events_while_away"
  test "a page that mounts mid-turn shows storage, then the ring, each message once", %{
    conn: conn,
    s: s
  } do
    FakeHarness.put_env(FakeHarness,
      history: [
        %{message_id: "u-1", role: :user, text: "First", tools: [], at: nil},
        %{message_id: "msg_01", role: :assistant, text: "One", tools: [], at: nil},
        %{message_id: "u-2", role: :user, text: "Second", tools: [], at: nil},
        %{message_id: "msg_02", role: :assistant, text: "Two", tools: [], at: nil}
      ]
    )

    ring =
      replay!([
        %{event: "text_delta", message_id: "msg_02", text: "Two"},
        %{event: "message_done", message_id: "msg_02"},
        %{event: "text_delta", message_id: "msg_03", text: "Thr"}
      ])

    more = replay!([%{event: "text_delta", message_id: "msg_03", text: "ee"}])

    id = start!(s.pm)
    await_event(id, {:session_started, _})
    :ok = Runtime.send_message(id, "m-2", "!replay #{ring}\n!approval Bash\n!replay #{more}")
    await_event(id, {:approval_requested, _})

    view = page(conn, ~p"/chat/triage-pm")
    msgs = Enum.filter(ids(view), &String.starts_with?(&1, "entry-msg-"))
    assert msgs == ["entry-msg-msg_01", "entry-msg-msg_02", "entry-msg-msg_03"]
    assert has_element?(view, "#entry-msg-msg_03", "Thr")

    :ok = Runtime.answer(id, "req-1", :allow)
    await_event(id, {:turn_done, _})
    wait_for(view, "#entry-msg-msg_03", "Three")
    assert Enum.count(ids(view), &(&1 == "entry-msg-msg_03")) == 1
  end

  ## The approval object

  @tag spec: "ontic.web.threads.req.approval_object"
  @tag spec: "ontic.deploy.req.in_app_update"
  test "local and peer answers leave an ask pending during an update", %{conn: conn, s: s} do
    dir = Ontic.TestTmp.dir!("thread-drain")
    Ontic.TestEnv.put(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :state, dir))
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    view = page(conn, ~p"/chat/triage-pm")
    {:ask, hold} = ask!(id, "git push", "req-1")
    say(view, "!approval Bash", "m-1")
    await_event(id, {:approval_requested, _})
    button = open_item(view, "#ask-#{hold.ref}") <> "-allow-once"
    assert has_element?(view, button)
    File.touch!(Ontic.Ops.Quiet.drain_file())

    view |> element(button) |> render_click()
    assert has_element?(view, "#toasts", "Ontic is updating")
    assert has_element?(view, button)

    response =
      build_conn()
      |> Plug.Conn.assign(:peer_name, "homebox")
      |> OnticWeb.Peer.OperatorController.approve(%{
        "kind" => "ask",
        "id" => "ask-#{hold.ref}",
        "decision" => "deny",
        "idempotency_key" => Ecto.UUID.generate()
      })

    assert %{"error" => "Ontic is updating." <> _} = json_response(response, 409)
    assert Holds.get(hold.ref).status == :pending
    assert Runtime.info(id).status == :waiting
  end

  @tag spec: "ontic.web.threads.scenario.allow_once_on_phone"
  test "Allow once on the phone resolves the ask, and both pages show the receipt", %{
    conn: conn,
    s: s,
    log: log
  } do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    desk = page(conn, ~p"/chat/triage-pm")
    phone = page(conn, ~p"/chat/triage-pm")

    {:ask, hold} = ask!(id, "gh pr view 2141 --comments", "req-1")
    say(desk, "Read the PR comments\n!approval Bash", "m-1")
    await_event(id, {:approval_requested, _})

    object = "#wb-ask-#{hold.ref}"

    for view <- [desk, phone] do
      open_item(view, "#ask-#{hold.ref}")
      wait_for(view, "#{object}-tray", "Allow gh pr")
      assert has_element?(view, "#{object}-lamp", "Your call")
      assert has_element?(view, "#{object}-input", "gh pr view 2141 --comments")

      buttons =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#{object} [data-scope=safe] button")
        |> Enum.map(&LazyHTML.text/1)
        |> Enum.map(&String.trim/1)

      assert buttons == ["Deny", "Allow for this session", "Allow once"]
    end

    phone |> element("#{object}-allow-once") |> render_click()

    assert %{status: :approved, result: "Allowed once.", decided_via: :ontic} = Holds.get(hold.id)
    wait(fn -> entries(log, "approval") |> Enum.map(& &1["value"]) == ["allow"] end)

    for view <- [desk, phone] do
      wait_for(view, "#{object}-receipt", "Allowed once")
      refute has_element?(view, "#{object} button")
    end

    assert has_element?(phone, "#toast-info", "Allowed once.")
    refute has_element?(phone, "#toasts button", "Undo")
  end

  @tag spec: "ontic.web.threads.req.approval_object"
  @tag spec: "ontic.web.threads.scenario.allow_for_session"
  @tag spec: "ontic.web.threads.scenario.deny_then_stale_allow"
  @tag spec: "ontic.web.threads.scenario.ask_settled_by_session_end"
  test "Allow for this session answers the next same call at once, and a held call offers only Deny and Allow once",
       %{conn: conn, s: s} do
    id = start!(s.pm, permission: :ask)
    await_event(id, {:session_started, _})
    view = page(conn, ~p"/chat/triage-pm")

    {:ask, hold} = ask!(id, "mix test", "req-1")
    say(view, "Run the tests\n!approval Bash", "m-1")
    await_event(id, {:approval_requested, _})
    card = open_item(view, "#ask-#{hold.ref}")
    view |> element(card <> "-allow-session") |> render_click()
    assert %{status: :approved, result: "Allowed for this session."} = Holds.get(hold.id)
    await_event(id, {:turn_done, _})

    assert :allow = ask!(id, "mix test", "req-2")

    {:ask, rm} = ask!(id, "rm -rf /Users/example/Documents/old-exports", "req-2")
    say(view, "Clean up\n!approval Bash", "m-2")
    await_event(id, {:approval_requested, %{request_id: "req-2"}})
    card = open_item(view, "#ask-#{rm.ref}")
    assert has_element?(view, card <> "-allow-once")

    buttons =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(card <> " [data-scope=safe] button")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    assert buttons == ["Deny", "Allow once"]
  end

  # As after a restart on a busy machine, when a command runs for minutes and says nothing.
  @tag spec: "ontic.web.threads.req.async_history"
  test "a session that answers late is not taken for ended", %{conn: conn, s: s} do
    id = start!(s.chief)
    await_event(id, {:session_started, _})
    :ok = Runtime.send_message(id, "m-late", "!reply It runs.\n!tool Bash k6 run load.js\n!hang")
    await_event(id, {:tool_started, _})

    runtime = Ontic.Env.get(Runtime, [])
    FakeHarness.put_env(Runtime, Keyword.put(runtime, :call_timeout, 100))
    :sys.suspend(Runtime.whereis(id))
    {:ok, view, _html} = live(conn, ~p"/chat/chief-of-staff")
    wait_for(view, "#reads-late")
    assert has_element?(view, "#thread-state", "Working")
    FakeHarness.put_env(Runtime, runtime)
    :sys.resume(Runtime.whereis(id))

    wait_for(view, "#entries", "It runs.")
    wait_for(view, "#work-row .o-live-dot")
    refute has_element?(view, "#reads-late")
    assert has_element?(view, "#thread-state", "Working")
  end

  @tag spec: "ontic.web.threads.req.async_history"
  test "a session that dies before it answers is over on the page too", %{conn: conn, s: s} do
    id = start!(s.chief)
    await_event(id, {:session_started, _})
    pid = Runtime.whereis(id)
    runtime = Ontic.Env.get(Runtime, [])
    FakeHarness.put_env(Runtime, Keyword.put(runtime, :call_timeout, 100))
    :sys.suspend(pid)
    {:ok, view, _html} = live(conn, ~p"/chat/chief-of-staff")
    wait_for(view, "#reads-late")

    # As when the page came before there was a process to watch.
    :sys.replace_state(view.pid, fn state ->
      Process.demonitor(state.socket.assigns.session_ref, [:flush])
      state
    end)

    kill!(pid)
    wait(fn -> not has_element?(view, "#reads-late") end)
    assert :sys.get_state(view.pid).socket.assigns.session_id == nil
  end

  ## Turns that end early

  @tag spec: "ontic.web.threads.req.turn_end_lines"
  @tag spec: "ontic.web.threads.scenario.crash_resumable"
  @tag spec: "ontic.web.threads.scenario.hang_not_resumable"
  @tag spec: "ontic.web.threads.scenario.hang_stopped_turn_line"
  @tag spec: "ontic.web.threads.scenario.restart_resumed_by_id"
  test "a crash names the exit and the time, and the next message resumes it by id", %{
    conn: conn,
    s: s,
    log: log
  } do
    started = start!(s.chief)
    await_event(started, {:session_started, _})
    view = page(conn, ~p"/chat/chief-of-staff")
    wait(fn -> length(starts(log)) == 1 end)
    [%{"session" => id}] = starts(log)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    wait(fn -> :sys.get_state(view.pid).socket.assigns.presence == :idle end)

    say(view, "Check bw-7q2\n!exit 137", "m-6")
    await_status(id, :ended)
    session = Repo.get!(Session, id)
    assert session.end_reason == :crashed
    object = "#ended-#{id}"

    wait_for(view, object, "Turn ended")
    refute has_element?(view, "#{object}-lamp")

    assert has_element?(
             view,
             "#{object}-title",
             "Claude exited mid-turn #{Ontic.Stamp.at(session.ended_at)}"
           )

    assert has_element?(
             view,
             "#{object}-next",
             "Your next message resumes it on Claude, personal."
           )

    assert has_element?(view, object, "Claude exited with code 137 on the personal profile.")

    # While Retry is offered, a fresh / starts nothing, so a Retry keeps
    # the handoff.
    again = page(conn, ~p"/chat/chief-of-staff")
    assert has_element?(again, object)
    assert has_element?(again, "#thread-state[data-presence=stuck]", "Stuck")
    assert length(starts(log)) == 1

    say(view, "Go on", "m-7")
    wait(fn -> length(starts(log)) == 2 end)
    assert List.last(starts(log))["resume"] == session.harness_session_id
  end

  @tag spec: "ontic.web.threads.req.turn_end_lines"
  @tag spec: "ontic.runtime.session.req.silent_turn"
  test "a turn that ends without an answer says so, also after a reload", %{conn: conn, s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    view = page(conn, ~p"/chat/triage-pm")

    say(view, "Triage the queue\n!usage 1 0", "m-2")
    line = "#entry-sys-silent-1"
    wait_for(view, line, "Claude ended the turn without an answer")
    assert has_element?(view, line, "Ontic does not know why. Send a message to continue.")

    again = page(conn, ~p"/chat/triage-pm")
    wait_for(again, line, "Claude ended the turn without an answer")

    say(again, "Again\n!reply Two wait.", "m-3")
    wait_for(again, "#entries", "Two wait.")
    await_status(id, :idle)
    refute has_element?(again, "#entry-sys-silent-2")
  end

  @tag spec: "ontic.web.threads.req.turn_end_lines"
  @tag spec: "ontic.runtime.session.req.failed_turn_words"
  test "a turn that failed says why in the same words after a reload, once", %{conn: conn, s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    view = page(conn, ~p"/chat/triage-pm")
    words = "Claude ended the turn with an error: the model is not there."

    say(view, "!replay #{replay!([%{event: "notice", text: words}])}", "m-2")
    line = "#entry-sys-failed-#{id}-1"
    wait_for(view, line, words)
    await_status(id, :idle)

    again = page(conn, ~p"/chat/triage-pm")
    wait_for(again, line, words)
    assert length(String.split(render(again), words)) == 2

    :ok = Runtime.end_session(id)
    await_status(id, :ended)
    wait_for(page(conn, ~p"/chat/triage-pm"), line, words)
  end

  @tag spec: "ontic.web.threads.req.retry_allowed_profiles"
  @tag spec: "ontic.runtime.session.req.recovery_report"
  test "an agent a restart stopped says why, and one tap starts it again on its login", %{
    conn: conn,
    s: s,
    log: log
  } do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    :ok = Runtime.end_session(id, :host_restarted)
    await_status(id, :ended)
    :ok = Ontic.Runtime.Recovery.Report.stopped(id, {:refused, "Claude work was off."})

    view = page(conn, ~p"/chat/triage-pm")
    object = "#ended-#{id}"
    wait_for(view, "#{object}-retry", "Retry on Claude, work")
    assert has_element?(view, object, "The agent could not go on by itself. Claude work was off.")
    refute has_element?(view, "#{object}-retry-form")

    view |> element("#{object}-retry") |> render_click()
    wait(fn -> length(starts(log)) == 2 end)
  end

  @tag spec: "ontic.web.threads.req.turn_end_lines"
  @tag spec: "ontic.web.threads.req.retry_allowed_profiles"
  @tag spec: "ontic.web.threads.scenario.quota_retry_list"
  test "a quota object names the reset and lists the logins of its own domain first, the spent one last of them",
       %{
         conn: conn,
         s: s
       } do
    usage!([
      {"claude", "personal", 10},
      {"claude", "k3", 20},
      {"codex", "team", 30},
      {"codex", "work", 45},
      {"codex", "personal", 80}
    ])

    id = start!(s.pm)
    await_event(id, {:session_started, _})
    view = page(conn, ~p"/chat/triage-pm")

    say(view, "Triage the queue\n!quota 2026-12-05T14:00:00Z", "m-2")
    await_status(id, :ended)
    session = Repo.get!(Session, id)
    assert session.end_reason == :quota

    object = "#ended-#{id}"
    wait_for(view, "#{object}-title", "hit its quota")

    assert has_element?(
             view,
             object,
             "The quota resets #{Ontic.Stamp.at(~U[2026-12-05 14:00:00Z])}."
           )

    assert has_element?(
             view,
             "#{object}-next",
             "Your next message resumes it on Claude, work."
           )

    settle(view)

    offered =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#{object}-retry-form input[name=pair]")
      |> LazyHTML.attribute("value")

    # Triage is a work project: the same program there first, and personal only after all of work,
    # however much is left on it.
    assert Enum.take(offered, 2) == ["claude:k3", "codex:work"]
    domain = fn pair -> pair |> pair() |> Ontic.Domains.domain_of() end
    {work, personal} = Enum.split_while(offered, &(domain.(&1) == :work))
    assert List.last(work) == "claude:work"
    assert hd(personal) == "claude:personal"
    assert Enum.all?(personal, &(domain.(&1) == :personal))
    assert has_element?(view, "#{object}-retry", "Retry on Claude, k3")

    assert offered ==
             Enum.map(
               Thread.retry(Thread.load("triage-pm"), session).allowed,
               &"#{&1.harness}:#{&1.profile}"
             )

    assert has_element?(view, "#{object}-retry-claude\\:personal", "90% left")
  end

  defp pair(value) do
    [harness, profile] = String.split(value, ":")
    {String.to_existing_atom(harness), profile}
  end

  @tag spec: "ontic.web.threads.req.retry_allowed_profiles"
  test "Antigravity's one login comes last of its domain after its quota ran out, whatever the project called it" do
    usage!([{"claude", "personal", 60}, {"codex", "team", 80}, {"antigravity", "default", 5}])

    for profile <- ["default", "personal", "work"] do
      ended = %Session{harness: :antigravity, profile: profile, end_reason: :quota}
      offered = Thread.retry(Thread.load("triage-pm"), ended).allowed
      spent = Enum.find(offered, &(&1.harness == :antigravity))
      assert offered |> Enum.filter(&(&1.domain == spent.domain)) |> List.last() == spent
      assert length(offered) > 1
    end
  end

  @tag spec: "ontic.domains.req.retry_list"
  test "without a project the headroom alone orders the logins, whatever their domain" do
    usage!([{"claude", "personal", 10}, {"claude", "k3", 20}, {"codex", "team", 5}])
    ended = %Session{harness: :claude, profile: "work", end_reason: :quota}
    offered = Thread.retry(%Thread{kind: :chat, project: nil}, ended).allowed
    pairs = for login <- offered, do: "#{login.harness}:#{login.profile}"
    assert Enum.take(pairs, 2) == ["codex:team", "claude:personal"]
    assert List.last(pairs) == "claude:work"
  end

  @tag spec: "ontic.web.threads.req.turn_end_lines"
  @tag spec: "ontic.platform.profile_accounts"
  test "a turn on a profile with no login says so, not that a login expired", %{conn: conn, s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})

    Ontic.HostCatalog.put_for_test(%{
      profiles: %{claude: ["personal", "work"]},
      accounts: %{{:claude, "work"} => %{signed_in?: false, name: nil, at: DateTime.utc_now()}}
    })

    view = page(conn, ~p"/chat/triage-pm")
    say(view, "Triage the queue\n!login_expired", "m-2")
    await_status(id, :ended)

    wait_for(view, "#ended-#{id}-title", "Claude is not signed in on this machine")

    assert has_element?(
             view,
             "#ended-#{id}",
             "The work profile has no login here. Sign in to Claude"
           )

    refute has_element?(view, "#ended-#{id}", "login expired")
  end

  @tag spec: "ontic.web.threads.req.retry_allowed_profiles"
  test "Retry offers every login, the project's own domain and program first, and starts there with the handoff",
       %{conn: conn, log: log} do
    usage!([{"claude", "personal", 10}, {"codex", "team", 30}, {"antigravity", "personal", 70}])
    %{agent: env} = env_pm!()

    {:ok, _} =
      Agents.update(
        :owner,
        env,
        %{harness: :codex, profile: "personal", model: "gpt-5.5"},
        env.version
      )

    id = start!(Agents.get(env_slug()))
    await_event(id, {:session_started, _})
    view = page(conn, ~p"/chat/#{env_slug()}")
    say(view, "Plan\n!exit 137", "m-1")
    await_status(id, :ended)
    settle(view)

    object = "#ended-#{id}"

    offered =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#{object}-retry-form input[name=pair]")
      |> LazyHTML.attribute("value")

    # The project is personal, and so is the team login of the program that ended.
    assert Enum.take(offered, 3) == ["codex:team", "claude:personal", "antigravity:default"]

    for pair <- ~w(claude:work claude:k3 codex:work), do: assert(pair in offered)
    assert text(view, "#{object}-retry-claude\\:personal") == "Claude personal 90% left"

    view |> form("#{object}-retry-form", %{"pair" => "claude:personal"}) |> render_change()
    view |> element("#{object}-retry") |> render_click()
    wait(fn -> length(starts(log)) == 2 end)
    new = List.last(starts(log))["session"]
    assert %{harness: :claude, profile: "personal", model: model} = Repo.get!(Session, new)
    assert model == OnticWeb.AgentLive.Grid.model_for(:claude, "gpt-5.5")
    refute model == "gpt-5.5"
    wait(fn -> Enum.any?(prompts(log), &(&1["session"] == new)) end)
    assert Enum.find(prompts(log), &(&1["session"] == new))["text"] =~ "## Handoff"

    assert has_element?(
             view,
             "#toast-info",
             "Running the interrupted turn again on Claude, personal."
           )

    refute has_element?(view, "#toasts button", "Undo")
  end

  @tag spec: ["ontic.web.threads.req.retry_allowed_profiles", "ontic.web.shell.req.row_triage"]
  test "two Retry clicks on a stuck row from two tabs run the turn again once",
       %{conn: conn, log: log} do
    %{agent: env} = env_pm!()
    id = start!(env)
    await_event(id, {:session_started, _})
    view = page(conn, ~p"/chat/#{env_slug()}")
    say(view, "Plan\n!exit 137", "m-1")
    await_status(id, :ended)

    retry = fn -> OnticWeb.RailTriage.run(:retry, env_slug(), nil, id) end

    # Another tab dismissed it, then this one is drawn for an older crash.
    {:ok, settled} = Agents.settle(Agents.get(env_slug()))
    assert {:error, "This thread is not stuck any more" <> _} = retry.()
    assert Agents.get(env_slug()).settled_at
    {:ok, _} = Agents.unsettle(settled)
    older = Ecto.UUID.generate()
    assert {:error, _} = OnticWeb.RailTriage.run(:retry, env_slug(), nil, older)
    assert length(starts(log)) == 1

    answers = Task.await_many([Task.async(retry), Task.async(retry)], 15_000)

    assert [{:error, refused}, {:info, "Running " <> _}] = Enum.sort(answers)
    assert refused =~ "This thread is "

    wait(fn -> length(starts(log)) == 2 end)
    new = List.last(starts(log))["session"]
    wait(fn -> Repo.get!(Session, new).status == :idle end)

    # A tab still showing the stuck row, once the turn has ended well.
    assert {:error, "This thread is not stuck any more" <> _} = retry.()
    assert Enum.count(prompts(log), &(&1["session"] == new)) == 1
    assert length(starts(log)) == 2
  end

  @tag spec: "ontic.web.threads.req.retry_allowed_profiles"
  @tag spec: "ontic.web.threads.req.composer_quota"
  test "Retry elsewhere saves the pair, so the composer, ring and quota gauge read it and the object settles",
       %{conn: conn, log: log} do
    usage!([{"codex", "personal", 100}, {"claude", "personal", 10}])
    %{agent: env} = env_pm!()

    {:ok, _} =
      Agents.update(
        :owner,
        env,
        %{harness: :codex, profile: "personal", model: "gpt-6.3-astra", effort: :ultra},
        env.version
      )

    id = start!(Agents.get(env_slug()))
    await_event(id, {:session_started, _})
    view = page(conn, ~p"/chat/#{env_slug()}")
    say(view, "Plan\n!quota 2026-12-25T14:00:00Z", "m-1")
    await_status(id, :ended)
    settle(view)

    object = "#ended-#{id}"
    runs_on = &"#composer-model-picker [aria-label^='Runs on #{&1}']"
    effort = &"#composer-effort-picker [aria-label^='Effort #{&1}']"
    claude_ring = "#toolbar-ring-claude-cGVyc29uYWw[aria-current=true]"
    assert has_element?(view, runs_on.("Codex"))
    assert has_element?(view, effort.("Ultra"))
    assert has_element?(view, "#composer-quota[data-level=used_up]")
    assert has_element?(view, "#toolbar-ring-codex-cGVyc29uYWw[aria-current=true]")

    view |> form("#{object}-retry-form", %{"pair" => "claude:personal"}) |> render_change()
    view |> element("#{object}-retry", "Retry on Claude, personal") |> render_click()
    wait(fn -> length(starts(log)) == 2 end)
    new = List.last(starts(log))["session"]
    wait(fn -> Repo.get!(Session, new).status == :idle end)
    settle(view)

    # Claude takes no Ultra, so the saved pick runs at its default.
    assert %{harness: :claude, profile: "personal", effort: nil} =
             Agents.current_version(Agents.get(env_slug()))

    assert %Session{harness: :claude, profile: "personal"} = Repo.get!(Session, new)
    assert has_element?(view, runs_on.("Claude"))
    assert has_element?(view, effort.("Default"))
    refute has_element?(view, "#composer-quota")
    assert has_element?(view, claude_ring)
    assert has_element?(view, "#entries [data-entry=switch-divider][data-harness=claude]")

    # The object says where the turn started again and offers Retry no more.
    assert has_element?(view, "#{object}-next", "Started again on Claude, personal")
    refute has_element?(view, "#{object}-retry")
    refute has_element?(view, "#{object}-retry-form")

    # Another tab reads the same saved pick.
    other = page(conn, ~p"/chat/#{env_slug()}")
    settle(other)
    assert has_element?(other, runs_on.("Claude"))
    assert has_element?(other, claude_ring)
  end

  @tag spec: "ontic.web.threads.req.retry_allowed_profiles"
  test "Retry on a project thread saves its pick and drops an effort the new model's catalog lacks",
       %{conn: conn, log: log} do
    usage!([{"codex", "personal", 100}, {"claude", "personal", 10}])
    %{agent: env, project: project} = env_pm!()
    :ok = Catalog.put_for_test(:claude, "personal", [%{id: "opus", efforts: ~w(low medium high)}])

    {:ok, thread} =
      Ontic.Threads.create(
        %{project | lead_agent_id: env.id},
        %{
          title: "Side",
          harness: :codex,
          profile: "personal",
          model: "gpt-6.3-astra",
          effort: :xhigh
        },
        by: :owner
      )

    id = start!(env, thread_id: thread.id)
    await_event(id, {:session_started, _})
    view = page(conn, ~p"/chat/#{thread.id}")
    say(view, "Plan\n!quota 2026-12-25T14:00:00Z", "m-1")
    await_status(id, :ended)
    settle(view)

    view |> form("#ended-#{id}-retry-form", %{"pair" => "claude:personal"}) |> render_change()
    view |> element("#ended-#{id}-retry", "Retry on Claude, personal") |> render_click()
    wait(fn -> length(starts(log)) == 2 end)
    new = List.last(starts(log))["session"]

    # The catalog's Opus takes no Extra high, so the pick runs at its default,
    # and the PM's own definition stays as it was.
    assert %{harness: :claude, profile: "personal", model: "opus", effort: nil} =
             Ontic.Threads.get(thread.id)

    assert %Session{harness: :claude, profile: "personal", thread_id: tid} =
             Repo.get!(Session, new)

    assert tid == thread.id
    assert Agents.get(env_slug()).version == env.version
  end

  ## The thread header

  # The Triage PM's presence as each surface words it, with its
  # data-presence: the rail row and Your agents on /, its row on /threads
  # and its thread's header.
  defp presence_words(conn) do
    home = page(conn, ~p"/")
    threads = page(conn, ~p"/threads")
    thread = page(conn, ~p"/chat/triage-pm")
    agent = "#agent-state-" <> Ontic.Attention.Row.dom_id(["triage-pm"])

    for {view, selector, word} <- [
          {home, "#rail #thread-row-triage-pm", "[data-word]"},
          {home, agent, "[data-word]"},
          {threads, "#threads #thread-row-triage-pm", "[data-word]"},
          {thread, "#thread-state", nil}
        ],
        into: MapSet.new() do
      found = view |> doc() |> LazyHTML.query(selector)
      words = if word, do: LazyHTML.query(found, word), else: found
      {LazyHTML.attribute(found, "data-presence"), words |> LazyHTML.text() |> String.trim()}
    end
  end

  @tag spec: "ontic.web.shell.req.replied_rows"
  test "a chat whose newest turn failed reads Failed in the sidebar, on Threads and on Home until seen",
       %{conn: conn, s: s} do
    id = start!(s.pm)
    :ok = Runtime.send_message(id, "m-failed", "Read the inbox")
    await_event(id, {:turn_done, _})
    await_status(id, :idle)
    Repo.update_all(from(t in Turn, where: t.session_id == ^id), set: [stop_reason: "turn_error"])

    agent = "#agent-state-" <> Ontic.Attention.Row.dom_id(["triage-pm"])
    home = page(conn, ~p"/")
    assert has_element?(home, agent <> "[data-presence=idle] [data-word]", "Failed")
    assert has_element?(home, "#rail #thread-row-triage-pm [data-word]", "Failed")
    threads = page(conn, ~p"/threads")
    assert has_element?(threads, "#threads #thread-row-triage-pm [data-word]", "Failed")

    Ontic.Sessions.visit(s.pm, DateTime.utc_now())
    home = page(conn, ~p"/")
    assert has_element?(home, agent <> " [data-word]", "Idle")
    refute has_element?(home, "#rail #thread-row-triage-pm [data-word]", "Failed")
  end

  @tag spec: "ontic.web.shell.req.presence_words"
  @tag spec: "ontic.web.shell.req.presence_ring"
  test "the rail, /threads, Your agents and the thread header word one agent's presence the same way",
       %{conn: conn, s: s} do
    expect = fn presence -> MapSet.new([{[to_string(presence)], Presence.word(presence)}]) end

    assert presence_words(conn) == expect.(:off)

    id = start!(s.pm)
    await_event(id, {:session_started, _})
    assert presence_words(conn) == expect.(:idle)

    :ok = Runtime.send_message(id, "m-1", "Read the inbox\n!hang")
    await_status(id, :running)
    assert presence_words(conn) == expect.(:working)

    {:ask, _hold} = ask!(id, "mix test", "req-1")
    assert presence_words(conn) == expect.(:waiting)

    Runtime.end_session(id)
    await_status(id, :ended)
    again = start!(s.pm)
    await_event(again, {:session_started, _})
    :ok = Runtime.send_message(again, "m-2", "Plan\n!exit 137")
    await_status(again, :ended)
    assert presence_words(conn) == expect.(:stuck)

    # A draft from the crashed session waits on the owner, which wins over
    # stuck, and keeps waiting once a fresh session starts.
    draft!(s.pm, again)
    assert presence_words(conn) == expect.(:waiting)

    fresh = start!(s.pm)
    await_event(fresh, {:session_started, _})
    assert presence_words(conn) == expect.(:waiting)
  end

  defp draft!(agent, session_id, cites \\ []) do
    {:ok, hold} =
      Ledger.transact({:system, :test}, "A draft", fn _change ->
        n = Repo.one(from h in Holds.Hold, select: coalesce(max(h.n), 0)) + 1

        {:ok,
         Repo.insert!(%Holds.Hold{
           n: n,
           ref: Holds.Hold.ref(n),
           kind: :draft,
           cites: cites,
           agent_id: agent.id,
           session_id: session_id,
           tool: "slack_post_message",
           target: "Zuri Marlow",
           payload: %{"kind" => "slack_message", "body" => "Hi Zuri."}
         })}
      end)

    hold
  end

  # Session info holds the harness and profile picker at every width.
  defp pick(view, pair, picker \\ "#harness-select-phone") do
    unless has_element?(view, "#session-info"),
      do: view |> element("#thread-info") |> render_click()

    view |> element("#{picker}-menu [data-value='#{pair}']") |> render_click()
  end

  @tag spec: "ontic.web.threads.req.harness_select"
  @tag spec: "ontic.web.threads.req.harness_marks"
  @tag spec: "ontic.web.threads.scenario.select_offers_allowed_pairs"
  @tag spec: "ontic.web.threads.scenario.picker_marks_each_pair"
  test "the header names the agent and its picker offers every login, each with its mark",
       %{conn: conn} do
    env_pm!()
    view = page(conn, ~p"/chat/#{env_slug()}")

    assert has_element?(view, "#thread-header h1", "Env PM")
    assert has_element?(view, "#thread-header svg[data-shape]")

    # The composer shows where it runs, so the header carries no picker.
    assert has_element?(view, "#composer-model-picker-button svg[data-harness=claude]")
    refute has_element?(view, "#thread-header [id^=harness-select]")
    refute has_element?(view, "#thread-runs-phone")

    assert has_element?(
             view,
             "#thread-title-line #thread-title + #thread-definition[href='/agents/#{env_slug()}'][aria-label='Edit agent']"
           )

    view |> element("#thread-info") |> render_click()
    rows = view |> doc() |> LazyHTML.query("#harness-select-phone-menu [role=menuitemradio]")
    offered = LazyHTML.attribute(rows, "data-value")

    assert offered ==
             ~w(claude:work claude:k3 claude:personal codex:work codex:team codex:personal
                antigravity:default grok:personal)

    assert offered ==
             Enum.map(Thread.pairs(Thread.load(env_slug())), &"#{&1.harness}:#{&1.profile}")

    # Each row draws its harness's mark and name in that harness's color.
    for pair <- offered do
      [h, profile] = String.split(pair, ":")
      row = "#harness-select-phone-menu [data-value='#{pair}']"
      assert has_element?(view, "#{row} svg[data-harness=#{h}]")

      assert has_element?(
               view,
               "#{row} .text-harness-#{h}",
               Ontic.Harness.label(String.to_existing_atom(h))
             )

      if h != "antigravity" do
        assert has_element?(
                 view,
                 "#{row} [data-profile='#{profile}'] .size-3"
               )
      end
    end

    assert LazyHTML.attribute(rows, "aria-checked") ==
             ~w(false false true false false false false false)

    assert has_element?(view, "#harness-select-phone-button svg[data-harness=claude]")
    assert has_element?(view, "#harness-select-phone-button", "personal")

    work = page(conn, ~p"/chat/triage-pm")
    work |> element("#thread-info") |> render_click()

    assert has_element?(
             work,
             "#harness-select-phone-button [data-profile=work].text-domain-work .size-3"
           )
  end

  @tag spec: "ontic.web.threads.req.harness_select"
  @tag spec: "ontic.web.threads.scenario.swap_mid_turn_waits"
  @tag spec: "ontic.web.threads.scenario.swap_with_no_turn"
  test "a pick while a turn runs saves at once and waits for the turn; the old pick takes it back",
       %{conn: conn, s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    :ok = Runtime.send_message(id, "m-4", "!approval Bash")
    await_event(id, {:approval_requested, _})
    view = page(conn, ~p"/chat/triage-pm")
    n = s.pm.version

    %{harness: harness} = Agents.current_version(Agents.get("triage-pm"))
    saved = "#composer-model-picker-button svg[data-harness=#{harness}]"
    pending = "#composer-model-picker-button svg[data-harness=codex]"

    pick(view, "codex:work")
    assert has_element?(view, "#composer-switching", "Switches to Codex, work")
    assert has_element?(view, pending)
    assert Agents.get("triage-pm").version == n + 1
    assert %{status: :waiting, switching?: true} = Runtime.info(id)

    pick(view, "#{harness}:work")
    refute has_element?(view, "#composer-switching")
    assert has_element?(view, saved)
    assert %{status: :waiting, switching?: false} = Runtime.info(id)

    pick(view, "codex:work")
    # A page opened meanwhile offers Stop now too.
    late = page(conn, ~p"/chat/triage-pm")
    assert has_element?(late, "#composer-switching")

    # A message behind the turn starts the next session by itself.
    say(view, "Go on there", "m-5")
    assert has_element?(view, "#cancel-queued-m-5")
    view |> element("#switch-stop-now") |> render_click()
    await_status(id, :ended)
    assert Repo.get!(Session, id).end_reason == :harness_switched
    assert eventually(fn -> Runtime.lookup({:chat, s.pm.id}) not in [nil, id] end, 5_000)
    next = Runtime.lookup({:chat, s.pm.id})
    assert Repo.get!(Session, next).harness == :codex
    assert Repo.get_by!(Ontic.Runtime.Inbox.Row, message_id: "m-5").session_id == next
    assert eventually(fn -> not has_element?(view, "#cancel-queued-m-5") end, 5_000)
    refute has_element?(view, "#composer-switching")
  end

  @tag spec: "ontic.web.threads.req.session_info_in_view"
  @tag spec: "ontic.web.threads.req.harness_marks"
  @tag spec: "ontic.web.threads.scenario.session_info_at_the_bottom"
  test "Session info opens over the thread from either i button and closes again", %{
    conn: conn,
    s: s
  } do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    view = page(conn, ~p"/chat/triage-pm")
    %{harness: h} = Agents.current_version(Agents.get("triage-pm"))
    refute has_element?(view, "#session-info")

    button = "#thread-info"

    view |> element(button) |> render_click()
    assert has_element?(view, "#page-overlays #session-info[role=dialog][phx-hook$=Overlay]")
    assert has_element?(view, "#thread[data-inspector-open]")
    refute has_element?(view, "#thread-body #session-info")
    assert has_element?(view, "#{button}[aria-expanded=true]")
    assert has_element?(view, "#session-info-runs .text-harness-#{h} svg[data-harness=#{h}]")

    assert has_element?(
             view,
             "#session-info.o-inspector #inspector-tabs-context[aria-checked=true]"
           )

    refute has_element?(view, "#session-info[class*='desk:w-(--o-layout-pop)']")
    assert has_element?(view, "#session-info-runs [data-runs-on=tags]")

    assert has_element?(
             view,
             "#session-info-record[href='/sessions/#{id}']",
             ~r/^Open session$/
           )

    assert has_element?(view, "#session-info #harness-select-phone")
    assert has_element?(view, "#session-info #end-session")

    view |> element(button) |> render_click()
    refute has_element?(view, "#session-info")

    # Escape and a pointer down outside reach the page as close_info.
    view |> element("#thread-info") |> render_click()
    view |> element("#session-info") |> render_hook("close_info", %{})
    refute has_element?(view, "#session-info")
    refute has_element?(view, "#thread[data-inspector-open]")
  end

  @tag spec: "ontic.web.threads.req.permission_toggle"
  @tag spec: "ontic.runtime.floor.live_permission"
  @tag spec: "ontic.agents.permission_picker"
  test "the header switch saves Run free as a version and takes the live session gate-answered",
       %{conn: conn} do
    %{agent: agent} = env_pm!()
    id = start!(agent)
    await_event(id, {:session_started, _})
    view = page(conn, ~p"/chat/#{env_slug()}")

    assert has_element?(
             view,
             "#thread-header #permission-switch[role=switch][aria-checked=false]"
           )

    view |> element("#permission-switch") |> render_click()

    assert %{n: 2, permission: :run_free} = Agents.current_version(Agents.get(env_slug()))
    assert %{mode: :gate_answered} = Runtime.info(id)
    assert has_element?(view, "#permission-switch[aria-checked=true]")
    wait_for(view, "#entries", "Switched to Run free.")

    # The next session launches with the full run-free flags.
    :ok = Runtime.end_session(id)
    await_status(id, :ended)
    next = start!(Agents.get(agent.id))
    assert %{launch: %{permission: :run_free}} = :sys.get_state(Runtime.whereis(next))
  end

  @tag spec: "ontic.web.threads.req.follow_on_intent"
  test "the thread follows until they take the page: its hook watches sizes, not every change, and the ask pill lets go before it scrolls",
       %{conn: conn} do
    view = page(conn, ~p"/chat/triage-pm")

    # What the hook's one ResizeObserver watches: #main, the composer's dock
    # and #thread-body's blocks but the end spacer, which comes last.
    assert has_element?(
             view,
             "#main #thread-body[phx-hook$=ThreadScroll][data-thread=triage-pm] > #thread-end:last-child"
           )

    assert has_element?(view, "#thread-body > #entries[phx-update=stream]")
    assert has_element?(view, "#composer-dock[data-band=bottom] #ask-pill[phx-hook$=AskPill]")

    scroll = File.read!("assets/js/thread_scroll.js")
    assert scroll =~ "new ResizeObserver(entries => this.changed(entries))"
    assert scroll =~ "this.mo.observe(this.el, {childList: true})"

    # The one look below its own children wakes for four named attributes, never for a streamed word.
    assert ["{\n" <> _ = marks] =
             Regex.scan(~r/\{[^{}]*subtree[^{}]*\}/, scroll) |> List.flatten()

    assert marks =~ "attributeFilter: ["
    refute marks =~ ~r/childList|characterData/

    for event <- ~w(wheel touchmove pointerdown keydown selectionchange ontic:reveal),
        do: assert(scroll =~ ~s("#{event}"), event)

    # A scroll put off to the next frame checks the place it was meant for.
    assert scroll =~ "if (!this.gone && this.place === place) fun()"

    # A press counts by where it lands: an overlay scrollbar draws over
    # #thread-col, so the press's target is never the scroller.
    refute scroll =~ "e.target !== s"

    # Letting go, a switch and a send forget their last move down; a send scrolls
    # cleanly to the end and never pins their message to the top of the viewport
    # or inflates #thread-end to push earlier conversation off screen.
    for fun <- ~w(release open onSend) do
      [_indent, body] =
        Regex.run(~r/\n( +)#{fun}\([^)]*\) \{\n(.*?)\n\1\},/s, scroll, capture: :all_but_first)

      assert body =~ "this.down = 0", fun
    end

    assert has_element?(view, "#entries + #thread-pending[phx-update=ignore]")
    assert has_element?(view, "#dock-band #thread-return[inert] button#return-live")
    assert scroll =~ ~s|[s, "thread:send"|
    assert scroll =~ "if (!this.sends.delete(message_id)) this.onSend()"
    refute scroll =~ "this.mode = \"pin\""
    refute scroll =~ "this.anchor ="

    # The pill lands the ask through the one Reveal hook, which sends
    # ontic:reveal first and flashes once the scroll arrives.
    assert has_element?(
             view,
             ~s(#composer-dock #ask-reveal[phx-hook$=Reveal][data-on="ask:reveal"])
           )

    pill = HookSource.read!("lib/ontic_web/components/thread_components.ex", ".AskPill")

    assert pill =~
             ~s[window.dispatchEvent(new CustomEvent("phx:ask:reveal", {detail: {id: this.target.id}}))]

    refute pill =~ ~r/scrollIntoView|scrollBy|scrollTo|focus\(|classList|o-flash/
  end

  @tag spec: ["ontic.web.shell.req.placement", "ontic.web.shell.req.quick_act"]
  test "the ask pill still counts and opens a question that a busy thread pushed off the page",
       %{conn: conn, s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})

    {:ok, hold} =
      Holds.open_decision_ask(
        %{agent_id: s.pm.id, session_id: id, project_id: nil, turn: 1},
        %{
          topic: "Rounding",
          question: "Round each line or only the total?",
          options: [%{"label" => "Only the total"}, %{"label" => "Each line"}]
        }
      )

    view = page(conn, ~p"/chat/triage-pm")
    card = "#entries #decision-ask-#{hold.ref}"
    wait_for(view, card)

    steps =
      for n <- 1..130,
          event <- [
            %{event: "text_delta", message_id: "m-#{n}", text: "Step #{n}."},
            %{event: "message_done", message_id: "m-#{n}"}
          ],
          do: event

    say(view, "!replay #{replay!(steps)}", "busy")
    wait_for(view, "#entries", "Step 130.")
    refute has_element?(view, card)

    pill = "#composer-dock #ask-pill"
    assert has_element?(view, pill <> "[data-waiting='1'][data-open*='chat:triage-pm']")

    view |> element(pill) |> render_hook("open_workbench", %{"id" => "oldest"})
    view |> element("#wb-decision-ask-#{hold.ref}-opt-0") |> render_click()

    assert %{status: :pending, answer: %{"choice" => "Only the total"}} = Repo.reload!(hold)
    notice = Ledger.notice(Repo.get_by!(Ledger.Change, reason: "Answered #{hold.ref}").id)
    Phoenix.PubSub.broadcast(Ontic.PubSub, Ontic.Attention.topic(), {:ledger_changed, notice})
    wait_for(view, pill <> "[data-waiting='0']")

    {:ok, _sent} = Holds.send_answer(hold.id, DateTime.add(DateTime.utc_now(), 7))
    assert Repo.reload!(hold).status == :approved
  end

  ## One-line tool rows, rendered prose and the phone

  defp doc(view), do: view |> render() |> LazyHTML.from_fragment()

  defp text_at(doc, selector), do: doc |> LazyHTML.query(selector) |> LazyHTML.text()

  @tag spec: "ontic.web.threads.req.one_line_tool_rows"
  @tag spec: "ontic.web.threads.req.rendered_markdown"
  @tag spec: "ontic.web.threads.req.entries_and_chips"
  @tag spec: "ontic.web.threads.scenario.quiet_tool_rows"
  @tag spec: "ontic.web.threads.scenario.reply_renders_as_html"
  @tag spec: "ontic.runtime.session.req.derived_tool_events"
  test "after a reload the 14-call turn reads as one evidence row, its calls in words in its drawer, and its reply as HTML with chips",
       %{conn: conn, s: s} do
    at = DateTime.add(DateTime.utc_now(), -600)

    unsafe = %{
      message_id: "a-unsafe",
      role: :assistant,
      text: "Look: <script>alert(1)</script> and [x](javascript:alert(1))",
      tools: [],
      at: DateTime.to_iso8601(at)
    }

    FakeHarness.put_env(FakeHarness, history: UxqTurn.messages(at) ++ [unsafe])
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    view = page(conn, ~p"/chat/triage-pm")

    # One run for the whole turn, under its last message, as one row.
    assert [_one] = view |> doc() |> LazyHTML.query("#entries [data-entry=run]") |> Enum.to_list()
    refute has_element?(view, "#entries [id^=call-]")

    assert has_element?(
             view,
             "#entry-run-toolu_01UXQ01 a#run-toolu_01UXQ01-evidence[href='/chat/triage-pm?evidence=run-toolu_01UXQ01']",
             "14 commands"
           )

    view |> element("#run-toolu_01UXQ01-evidence") |> render_click()
    assert_patch(view, "/chat/triage-pm?evidence=run-toolu_01UXQ01")
    d = doc(view)

    work = text_at(d, "#evidence-work > p")
    assert work =~ "1 failed"
    assert work =~ "58s"

    for tool <- UxqTurn.tools() do
      line = text_at(d, "#evidence-drawer #call-" <> tool.id)
      assert line != "", "no line for #{tool.id}"
      refute line =~ "{"
      refute line =~ "mcp__"

      assert has_element?(
               view,
               "a#call-#{tool.id}[href='/chat/triage-pm?call=#{tool.id}&evidence=run-toolu_01UXQ01']"
             )
    end

    assert text_at(d, "#call-toolu_01UXQ01") =~ ~r/Read Jira\s+REM-4127\s+1 issue/
    assert text_at(d, "#call-toolu_01UXQ03") =~ "Recent commits to the poller backoff code"
    assert text_at(d, "#call-toolu_01UXQ09") =~ "developer.salesforce.com/"
    assert text_at(d, "#call-toolu_01UXQ06-error") =~ "You must be logged in to the server."
    assert has_element?(view, "#call-toolu_01UXQ06[data-status=failed]")

    reply = "#entry-msg-msg_01UXQa5"

    for tag <- ~w(h2 strong del ul code blockquote),
        do: assert(has_element?(view, "#{reply} #{tag}"), "no #{tag}")

    assert has_element?(view, "#{reply} pre code.language-json")
    assert has_element?(view, "#{reply} .md-table > table td", "Priya Natarajan")
    assert has_element?(view, "#{reply} a[target=_blank][rel='noopener noreferrer']", "REM board")
    assert has_element?(view, "#{reply} strong #msg-msg_01UXQa5-chip-0")
    assert has_element?(view, "#{reply} li #msg-msg_01UXQa5-chip-1")
    assert has_element?(view, "#{reply} td #msg-msg_01UXQa5-chip-2")
    # Copy reply sits on the turn's last message only.
    assert has_element?(view, "#msg-a-unsafe-copy[aria-label='Copy reply']")
    refute has_element?(view, "#msg-msg_01UXQa5-copy")
    assert has_element?(view, "#{reply} code", "[[#{UxqTurn.code_ref()}]]")

    prose = d |> LazyHTML.query("#{reply} :is(p, li, td, h2, blockquote)") |> LazyHTML.text()
    refute String.replace(prose, "[[#{UxqTurn.code_ref()}]]", "") =~ "[[f-"

    refute has_element?(view, "#entry-msg-a-unsafe script")
    refute has_element?(view, "#entry-msg-a-unsafe a")
    assert has_element?(view, "#entry-msg-a-unsafe", "<script>alert(1)</script>")
  end

  @tag spec: "ontic.web.threads.req.activity_turns"
  test "Activity holds the newest turn open and each older one as a line that leads to it and back",
       %{conn: conn, s: s} do
    at = DateTime.add(DateTime.utc_now(), -600)

    said = fn id, role, text, tools ->
      %{message_id: id, role: role, text: text, tools: tools, at: DateTime.to_iso8601(at)}
    end

    ran = fn id, name, input ->
      %{call_id: id, name: name, input: input, output: "ok"}
    end

    read = ran.("c-read", "Read", %{"file_path" => "tides.csv"})
    list = ran.("c-list", "Bash", %{"command" => "ls", "description" => "List the tables"})
    test = ran.("c-test", "Bash", %{"command" => "mix test", "description" => "Run the tests"})
    look = ran.("c-look", "Read", %{"file_path" => "rota.csv"})

    before = [
      said.("u-look", :user, "Read the rota", []),
      said.("a-look", :assistant, "Read.", [look]),
      said.("u-list", :user, "List them", []),
      said.("a-list", :assistant, "Two tables.", [%{read | call_id: "c-first"}, list]),
      said.("u-old", :user, "Run the tests", []),
      said.("a-old", :assistant, "One fails.", [
        read,
        %{list | call_id: "c-again"},
        Map.put(test, :error, true)
      ]),
      said.("u-talk", :user, "Thanks", []),
      said.("a-talk", :assistant, "You are welcome.", [])
    ]

    FakeHarness.put_env(FakeHarness, history: before ++ UxqTurn.messages(DateTime.add(at, 60)))
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    view = page(conn, ~p"/chat/triage-pm")
    render_click(view, "inspect_tab", %{"tab" => "work"})

    assert has_element?(view, "#activity-turns-title", "Latest turn")
    assert has_element?(view, "#activity-turns #call-toolu_01UXQ01", "REM-4127")
    # A turn that only talked has no line.
    assert view |> doc() |> LazyHTML.query("#activity-older > li") |> Enum.count() == 3
    # Each line names the step that failed, else the first that is not routine.
    assert has_element?(view, "#activity-turn-run-c-read", "Ran the tests")
    assert has_element?(view, "#activity-turn-run-c-read", "1 failed")
    refute has_element?(view, "#activity-turn-run-c-read", "tables")
    # It counts the steps as the thread does, and one alone needs no count.
    assert has_element?(view, "#activity-turn-run-c-read", "3 steps · 1 failed")
    assert has_element?(view, "#run-c-read-evidence", "3")
    assert has_element?(view, "#activity-turn-run-c-first", "Listed the tables")
    assert has_element?(view, "#activity-turn-run-c-look", "Read rota.csv")
    refute has_element?(view, "#activity-turn-run-c-look", "step")

    view |> element("#activity-turn-run-c-read") |> render_click()
    assert_patch(view, "/chat/triage-pm?evidence=run-c-read")
    assert has_element?(view, "#evidence-work #call-c-test")
    view |> element("#evidence-all") |> render_click()
    assert has_element?(view, "#activity-turns #call-toolu_01UXQ01")
    refute has_element?(view, "#evidence-drawer-title")

    # The turn that runs stands first, and the one before it becomes a line.
    :ok = Runtime.send_message(id, "m-now", "!tool Bash ls\n!hang")
    wait_for(view, "#activity-turns-title", "This turn")
    assert has_element?(view, "#activity-older #activity-turn-run-toolu_01UXQ01")
    assert has_element?(view, "#activity-turns [id^=evidence-work-] [id^=call-]")
  end

  @tag spec: "ontic.web.threads.req.evidence_fold"
  @tag spec: "ontic.web.threads.scenario.evidence_drawer"
  @tag spec: "ontic.web.threads.req.call_detail"
  @tag spec: "ontic.runtime.session.req.call_cache"
  @tag spec: "ontic.web.shell.req.placement"
  @tag spec: "ontic.web.shell.req.current_state"
  @tag spec: "ontic.web.shell.req.meaning_first"
  @tag spec: "ontic.web.shell.req.toast_undo"
  test "the evidence row opens the turn's drawer, a call opens inside it with Back, and Escape closes one layer at a time",
       %{conn: conn, s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    fixture = Path.join(Ontic.TestTmp.dir!("uxq"), "turn1.jsonl")
    File.write!(fixture, UxqTurn.fake_lines(1))
    view = page(conn, ~p"/chat/triage-pm")
    :ok = Runtime.send_message(id, "m-uxq", "!replay #{fixture}")
    await_event(id, {:turn_done, _})

    row = "#run-toolu_01UXQ01-evidence"
    wait_for(view, row)
    # It ended the turn while the page showed it, so it fades in.
    assert has_element?(view, "#entry-run-toolu_01UXQ01 [data-entry=run][data-fresh]")

    cols = view |> element("#thread-cols") |> render() |> LazyHTML.from_fragment()
    view |> element(row) |> render_click()
    assert_patch(view, "/chat/triage-pm?evidence=run-toolu_01UXQ01")

    # The drawer opens over the page in the shared sheet: from the right on
    # the desk, at the 92 percent detent on the phone. The thread's columns
    # do not change, so nothing in the thread moves. Escape (data-close)
    # closes it, and the row reads open.
    assert has_element?(
             view,
             "section#evidence-drawer[phx-hook$=Overlay][data-state=open][data-detents='large medium'][role=dialog]"
           )

    assert has_element?(view, "#thread[data-inspector-open]")
    assert has_element?(view, "#evidence-drawer[data-close*='/chat/triage-pm']")
    refute has_element?(view, "#evidence-drawer[data-close*='evidence=']")
    refute has_element?(view, "#evidence-drawer[class*='panel:sticky']")
    assert has_element?(view, "#{row}[aria-expanded=true][aria-current=true]")
    assert has_element?(view, "#{row}[href='/chat/triage-pm']")

    assert view
           |> element("#thread-cols")
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.attribute("class") ==
             LazyHTML.attribute(cols, "class")

    assert has_element?(view, "#evidence-drawer-title", "Triage PM")
    assert has_element?(view, "#evidence-work #call-toolu_01UXQ01", "Read Jira")
    refute has_element?(view, "#call-detail")

    # A call opens in the same drawer, with Back to the list; Escape now
    # goes back one layer.
    view |> element("#evidence-drawer #call-toolu_01UXQ01") |> render_click()
    assert_patch(view, "/chat/triage-pm?call=toolu_01UXQ01&evidence=run-toolu_01UXQ01")
    render_async(view)
    assert has_element?(view, "section#evidence-drawer[data-state=open]")
    refute has_element?(view, "#call-detail")
    refute has_element?(view, "#evidence-work")

    assert has_element?(
             view,
             "#evidence-drawer[data-close*='evidence=run-toolu_01UXQ01'][aria-labelledby=call-detail-title]"
           )

    assert has_element?(
             view,
             "a#call-back[href='/chat/triage-pm?evidence=run-toolu_01UXQ01']",
             "Evidence"
           )

    assert has_element?(view, "#call-detail-title", "Read Jira REM-4127")
    # The harness's raw tool name waits behind Show raw; the title says what
    # the call did.
    assert has_element?(
             view,
             "details#call-detail-raw-name:not([open]) #call-detail-name",
             "mcp__mcpd__jira_get_issue"
           )

    assert has_element?(view, "#call-detail-raw-name summary", "Show raw")
    refute has_element?(view, "#call-detail-title", "mcp__")
    assert has_element?(view, "#call-detail-asked", "issue_key")
    assert has_element?(view, "#call-detail-asked", "REM-4127")
    assert has_element?(view, "#call-detail-returned", "Poller backs off on 429")
    assert has_element?(view, "#call-detail-show-output", "Show raw JSON")
    assert has_element?(view, "#call-detail-raw[hidden]")
    view |> element("#call-detail-show-output") |> render_click()
    assert has_element?(view, "#call-detail-pretty-json", "Poller backs off on 429")
    assert has_element?(view, "#call-detail-returned-rows")
    assert has_element?(view, "#call-detail-show-output", "Hide raw JSON")

    view |> element("#inspector-tabs-usage") |> render_click()
    assert_patch(view, "/chat/triage-pm")
    view |> element("#inspector-tabs-evidence") |> render_click()
    assert_patch(view, "/chat/triage-pm?call=toolu_01UXQ01&evidence=run-toolu_01UXQ01")
    render_async(view)
    assert has_element?(view, "#call-detail-pretty-json", "Poller backs off on 429")

    view |> element("#call-detail-show-output") |> render_click()
    refute has_element?(view, "#call-detail-pretty-json")

    # Only the open row reads selected in the thread.
    assert [_one] =
             view
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("#entries [aria-current]")
             |> Enum.to_list()

    view |> element("#call-back") |> render_click()
    assert_patch(view, "/chat/triage-pm?evidence=run-toolu_01UXQ01")
    assert has_element?(view, "#evidence-work #call-toolu_01UXQ01")
    refute has_element?(view, "#call-detail-title")

    view |> element("#evidence-close") |> render_click()
    assert_patch(view, "/chat/triage-pm")
    refute has_element?(view, "#evidence-drawer")
    assert has_element?(view, "#{row}[aria-expanded=false]")
    refute has_element?(view, "#{row}[aria-current]")

    # A call's own link still opens its detail on its own, in the drawer the
    # call detail always had.
    view = page(conn, ~p"/chat/triage-pm?call=toolu_01UXQ06")
    render_async(view)

    assert has_element?(
             view,
             "section#call-detail[data-state=open][data-detents='medium large'][role=dialog]"
           )

    assert has_element?(view, "#call-detail-returned", "You must be logged in to the server")
    assert has_element?(view, "#call-detail-asked", "kubectl --context")
    refute has_element?(view, "#call-back")

    view = page(conn, ~p"/chat/triage-pm?call=toolu_nope")
    render_async(view)
    assert has_element?(view, "#call-detail-gone", "can't find this call in the session history")
  end

  @tag spec: "ontic.web.threads.req.evidence_fold"
  test "with a helper at work, Activity comes back to the turn or the list it left for Usage",
       %{conn: conn, s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})

    asked = %{kind: :helper, parent_session_id: id, title: "Reads the import", status: :running}
    helper = Ontic.ToolsHelpers.session!(s.pm, asked)

    {:ok, _} =
      Registry.register(Ontic.Runtime.Registry, Ontic.Helpers.Watcher.key(helper.id), nil)

    fixture = Path.join(Ontic.TestTmp.dir!("uxq"), "turn1.jsonl")
    File.write!(fixture, UxqTurn.fake_lines(1))
    view = page(conn, ~p"/chat/triage-pm")
    :ok = Runtime.send_message(id, "m-uxq", "!replay #{fixture}")
    await_event(id, {:turn_done, _})
    wait_for(view, "#run-toolu_01UXQ01-evidence")
    render_async(view)

    view |> element("#run-toolu_01UXQ01-evidence") |> render_click()
    assert_patch(view, "/chat/triage-pm?evidence=run-toolu_01UXQ01")
    view |> element("#inspector-tabs-usage") |> render_click()
    assert_patch(view, "/chat/triage-pm")
    view |> element("#inspector-tabs-evidence") |> render_click()
    assert_patch(view, "/chat/triage-pm?evidence=run-toolu_01UXQ01")
    assert has_element?(view, "section#evidence-drawer[data-state=open]")

    # Work on the evidence drawer shows the work list, and Usage then Work
    # lands on the list again.
    view |> element("#inspector-tabs-evidence") |> render_click()
    assert_patch(view, "/chat/triage-pm")
    render_async(view)
    assert has_element?(view, "#insp-helper-#{helper.id}")
    view |> element("#inspector-tabs-usage") |> render_click()
    view |> element("#inspector-tabs-evidence") |> render_click()
    render_async(view)
    assert has_element?(view, "#insp-helper-#{helper.id}")
    refute has_element?(view, "#evidence-drawer")
  end

  @tag spec: "ontic.web.threads.req.approval_object"
  @tag spec: "ontic.web.threads.req.one_line_tool_rows"
  @tag spec: "ontic.web.threads.req.phone_width"
  @tag spec: "ontic.web.threads.scenario.ask_under_owner_line"
  test "an ask stands in the thread where its call ran, in words, and the work row waits on the owner",
       %{conn: conn, s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})

    fixture = Path.join(Ontic.TestTmp.dir!("uxq-ask"), "push.jsonl")

    # Claude's PreToolUse hook opens the hold, then its stream asks.
    {:ask, hold} =
      Gate.ask(
        %{
          tool: "Bash",
          input: %{
            "command" => "git push origin poller-backoff",
            "description" => "Push the backoff branch"
          },
          tool_use_id: "call-req-9",
          request_id: "req-9"
        },
        %{session_id: id, cwd: Repo.get!(Session, id).cwd}
      )

    File.write!(
      fixture,
      Enum.map_join(
        [
          %{
            "event" => "tool_started",
            "call_id" => "call-req-9",
            "name" => "Bash",
            "summary" => "git push",
            "input" => %{
              "command" => "git push origin poller-backoff",
              "description" => "Push the backoff branch"
            }
          },
          %{
            "event" => "approval_requested",
            "request_id" => "req-9",
            "call_id" => "call-req-9",
            "tool" => "Bash"
          }
        ],
        &(Jason.encode!(&1) <> "\n")
      )
    )

    view = page(conn, ~p"/chat/triage-pm")
    say(view, "Ship it\n!replay #{fixture}\n!hang", "m-push")

    wait_for(view, "#entry-ask-#{hold.ref} #ask-#{hold.ref}")
    refute has_element?(view, "#entries [id^=entry-run-]")
    # The hold was stored before, so its ask can stand here before the page hears of the wait.
    wait_for(view, "#work-row-text", "Waiting on you")
    assert has_element?(view, "#ask-#{hold.ref}", "git push origin poller-backoff")
    card = open_item(view, "#ask-#{hold.ref}")
    assert has_element?(view, card <> "-tray", "Allow git push")

    assert has_element?(
             view,
             card <> "-title",
             "Triage PM wants to push the backoff branch"
           )

    assert has_element?(view, card <> "-asked", ~r/^\s*Asked at/)

    assert has_element?(view, card <> "-input", "git push origin poller-backoff")
  end

  ## Deep links

  @tag spec: "ontic.web.threads.req.deep_links"
  @tag spec: "ontic.web.threads.scenario.settled_item_link"
  test "a deep link to a settled hold pins its receipt, with no Approve or Deny", %{
    conn: conn,
    s: s
  } do
    worker =
      Ontic.ToolsHelpers.session!(s.worker, %{
        kind: :worker,
        ticket_ref: "bw-3m8",
        status: :ended,
        end_reason: :finished
      })

    approved = DateTime.utc_now() |> DateTime.add(-90, :minute)

    {:ok, {_change, hold}} =
      Ledger.transact({:system, :test}, "A spent hold", fn _change ->
        {:ok,
         Repo.insert!(%Ontic.Holds.Hold{
           n: 28,
           ref: "h-28",
           kind: :tool,
           class: :remote_delete,
           agent_id: s.worker.id,
           session_id: worker.id,
           tool: "Bash",
           target: "git push origin --delete bw-3m8",
           payload: %{"command" => "git push origin --delete bw-3m8", "cwd" => "/tmp"},
           status: :approved,
           result: "Approved. The allowance runs once.",
           used_at: DateTime.add(approved, 60, :second),
           updated_at: approved
         })}
      end)

    view = page(conn, ~p"/chat/bw-3m8?item=h-28")

    assert ObjectComponents.receipt_text(hold) =~ ~r/\AApproved .+\. It ran .+\.\z/

    assert has_element?(
             view,
             "#pinned-item #pinned-hold-#{hold.ref}",
             ObjectComponents.receipt_text(hold)
           )

    # What is answered waits for a tap, and its card has nothing to press.
    assert has_element?(view, "#thread-workbench[data-state=closed][inert]")
    view |> element("#pinned-hold-#{hold.ref}-marker") |> render_click()
    assert has_element?(view, "#wb-hold-#{hold.ref}-receipt", "It ran")
    refute has_element?(view, "#wb-hold-#{hold.ref} button")
  end

  ## Lists and phone nav

  @tag spec: "ontic.web.threads.req.thread_lists"
  @tag spec: "ontic.web.threads.scenario.lists_hide_templates_and_system"
  @tag spec: "ontic.web.threads.req.discoverable"
  test "the rail lists chat agents and live workers only, each as #thread-row-<slug>", %{
    conn: conn,
    s: s
  } do
    Ontic.ToolsHelpers.session!(s.worker, %{kind: :worker, ticket_ref: "bw-9k1", status: :running})

    Ontic.ToolsHelpers.session!(s.extractor, %{kind: :extractor, status: :running})
    Ontic.ToolsHelpers.session!(s.extractor, %{kind: :extractor, status: :running})
    Ontic.ToolsHelpers.session!(s.pm, %{kind: :eval, status: :running})

    view = page(conn, ~p"/")
    assert has_element?(view, "#rail #thread-row-triage-pm[href='/chat/triage-pm']")
    assert has_element?(view, "#rail #thread-row-bw-9k1[href='/chat/bw-9k1']")
    refute has_element?(view, "#thread-row-worker")
    refute has_element?(view, "#thread-row-backfill-extractor")
    assert has_element?(view, "#rail #thread-row-chief-of-staff[href='/chat/chief-of-staff']")
    assert Enum.count(Nav.thread_children()) == 4
    assert Nav.parent("/chat/:slug") == %{place: :home, via: "thread-row-triage-pm"}
  end

  @tag spec: "ontic.web.threads.req.phone_nav"
  @tag spec: "ontic.web.threads.scenario.phone_nav_in_thread"
  @tag spec: "ontic.web.threads.req.discoverable"
  @tag spec: "ontic.web.threads.scenario.nav_finds_threads_and_sessions"
  @tag spec: "ontic.web.shell.req.keyboard_viewport"
  test "inside a thread the header's back link carries Threads and its count, and no tab bar renders; outside, #tab-threads does",
       %{conn: conn} do
    view = page(conn, ~p"/chat/triage-pm")
    refute has_element?(view, "#tabbar")
    # One way back to Threads: the header's, so the composer keeps its width.
    refute has_element?(view, "#composer-threads")
    assert has_element?(view, "#thread-back[href='/threads']", "Threads")
    # The header is one row on the phone: the chevron is Back and goes to
    # Threads, with no history row and no history stepping. Search sits in
    # More, so the header holds Activity, Ledger and More.
    refute has_element?(view, "#phone-history")
    refute has_element?(view, "#thread-back[data-history-back]")
    refute has_element?(view, "#thread-header #thread-search")
    refute has_element?(view, "#page-search")
    home = page(conn, ~p"/")
    assert has_element?(home, "#thread-header #page-search[aria-controls=palette]", "")
    refute has_element?(home, "#thread-more-search")
    assert has_element?(view, "#thread-more #thread-more-search[aria-controls=palette]")
    assert has_element?(view, "#rail #thread-row-triage-pm[aria-current=page]")
    refute has_element?(view, "#nav-home[aria-current]")
    assert page_title(view) =~ "Triage PM"

    header =
      render_component(&ThreadComponents.thread_header/1,
        thread: nil,
        presence: :off,
        waiting: 3
      )
      |> LazyHTML.from_fragment()

    assert Enum.count(
             LazyHTML.query(
               header,
               ~s(#thread-back[href="/threads"][aria-label="Threads, 3 waiting on you"] #thread-back-count)
             )
           ) == 1

    assert header |> LazyHTML.query("#thread-back-count") |> LazyHTML.text() |> String.trim() ==
             "3"

    home = page(conn, ~p"/")
    assert has_element?(home, "#thread-row-triage-pm")

    project = page(conn, ~p"/projects/triage")
    assert has_element?(project, "#tab-threads[href='/threads']")
    refute has_element?(project, "#phone-history")
    assert has_element?(project, "#page-bar #page-back[href='/projects']", "Projects")

    assert Nav.active(ThreadLive, :home, %{}) == :home
    assert Nav.active(ThreadLive, :show, %{"slug" => "triage-pm"}) == {:thread, "triage-pm"}
    assert Nav.place(:threads).phone == :tab
  end

  ## No conversation text in the database

  @tag spec: "ontic.web.threads.req.pages_copy_nothing"
  @tag spec: "ontic.web.threads.scenario.turn_text_not_stored"
  test "sending, streaming and reconnecting leave no turn text in any table", %{conn: conn, s: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    page(conn, ~p"/chat/triage-pm")
    phone = page(conn, ~p"/chat/triage-pm")

    say(
      phone,
      "Canary prompt CANARY-THREAD-01\n!emit 29\n!reply CANARY-REPLY-01\n!tool Bash echo\n!tool_done CANARY-TOOL-01",
      "m-canary"
    )

    await_event(id, {:turn_done, _})
    wait(fn -> render(phone) =~ "CANARY-TOOL-01" end)
    page(conn, ~p"/chat/triage-pm")

    for {table, rows} <- table_texts(),
        canary <- ~w(CANARY-THREAD-01 CANARY-REPLY-01 CANARY-TOOL-01) do
      refute rows =~ canary, "#{table} holds #{canary}"
    end
  end

  @tag spec: "ontic.web.threads.req.composer_chips"
  @tag spec: "ontic.web.threads.req.message_menu"
  test "six complete element captures fold before preview clipping and copy in full", %{
    conn: conn,
    s: s
  } do
    start!(s.pm)
    view = page(conn, ~p"/chat/triage-pm")
    html = String.duplicate("x", 700)

    blocks =
      Enum.map_join(1..6, "\n\n", fn n ->
        "On `#pick-#{n}` at `/settings` in Ontic (the \"Settings\" page, dark; 30×44 at 0,0 in 390×844):\n```html\n<div>#{html}</div>\n```"
      end)

    assert byte_size(blocks) > 4096
    first = hd(String.split(blocks, "\n\n"))

    for {mid, context, caption} <- [
          {"short", first, "Small"},
          {"six", blocks, "Check all"},
          {"long", first, String.duplicate("a", 4100) <> "end"}
        ] do
      upload =
        file_input(view, "#composer-image-upload", :images, [
          %{
            name: "test.png",
            content: Ontic.Parts.SnapStub.png(),
            type: "image/png",
            last_modified: 1
          }
        ])

      render_upload(upload, "test.png")
      text = context <> "\n\n" <> caption
      say(view, text, mid)
      id = "you-" <> mid
      assert has_element?(view, "##{id}-context", "#pick-1")
      if mid == "six", do: assert(has_element?(view, "##{id}-context", "#pick-6"))
      bubble = "#entry-#{id} [data-bubble]"
      refute has_element?(view, bubble, "Settings")

      if mid == "long" do
        assert has_element?(view, bubble, "…")
        view |> element("##{id}-show") |> render_click()
      else
        refute has_element?(view, "##{id}-show")
      end

      assert has_element?(view, bubble, caption)
      render_hook(view, "msg_ctx_open", %{"kind" => "you", "id" => id, "text" => caption})

      assert [^text] =
               view
               |> element("#msg-ctx-copy")
               |> render()
               |> LazyHTML.from_fragment()
               |> LazyHTML.query("#msg-ctx-copy")
               |> LazyHTML.attribute("data-copy-menu")

      view |> element("#msg-ctx-quote") |> render_click()
      assert_push_event(view, "composer:chips", %{chips: [%{kind: :quote, body: ^text}]})

      view
      |> element("#composer-chips button[aria-label='Remove the quote from You']")
      |> render_click()
    end
  end

  @tag spec: "ontic.web.threads.req.message_menu"
  test "several empty lines of a prompt show as one, and Copy keeps them all", %{conn: conn, s: s} do
    start!(s.pm)
    view = page(conn, ~p"/chat/triage-pm")
    text = "Stop the filter.\n\n\n \n\n\n  Then ship it.\n\nThanks."
    say(view, text, "spoken")

    [bubble] =
      view
      |> element("#entry-you-spoken [data-bubble]")
      |> render()
      |> LazyHTML.from_fragment()
      |> Enum.map(&LazyHTML.text/1)

    assert bubble == "Stop the filter.\n\n  Then ship it.\n\nThanks."
    render_hook(view, "msg_ctx_open", %{"kind" => "you", "id" => "you-spoken", "text" => bubble})

    assert [^text] =
             view
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("#msg-ctx-copy")
             |> LazyHTML.attribute("data-copy-menu")
  end

  @tag spec: "ontic.web.threads.req.image_attachments"
  @tag spec: "ontic.runtime.session.req.image_messages"
  test "the composer removes an image, sends another, and draws its thumbnail", %{
    conn: conn,
    s: s
  } do
    id = start!(s.pm)
    view = page(conn, ~p"/chat/triage-pm")

    bytes =
      Base.decode64!(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aCioAAAAASUVORK5CYII="
      )

    for action <- [:remove, :send] do
      upload =
        file_input(view, "#composer-image-upload", :images, [
          %{
            name: "test.png",
            content: bytes,
            type: "image/png",
            last_modified: 1
          }
        ])

      render_upload(upload, "test.png")
      assert has_element?(view, "#composer-images img")

      if action == :remove do
        view |> element("#composer-images button[aria-label='Remove test.png']") |> render_click()
        refute has_element?(view, "#composer-images")
      end
    end

    say(view, "", "image-only")
    assert has_element?(view, "#entry-you-image-only img[loading=lazy]")
    refute has_element?(view, "#composer-images")
    row = Repo.get_by!(Ontic.Runtime.Inbox.Row, session_id: id, message_id: "image-only")
    assert [%{id: image_id}] = Ontic.Runtime.Inbox.Row.images(row.attachments)
    assert {:ok, ^bytes, "image/png"} = Ontic.Attachments.read(image_id, true)
    assert has_element?(view, "#entry-you-image-only button[aria-haspopup=dialog]")

    assert has_element?(
             view,
             "#entry-you-image-only [role=dialog] button[aria-label='Close image']"
           )
  end

  @tag spec: "ontic.web.threads.req.image_once"
  test "a Read of a picture then thread.show_image of it shows one captioned picture",
       %{conn: conn, s: s} do
    data =
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aCioAAAAASUVORK5CYII="

    path = Path.join(Ontic.TestTmp.dir!("read-then-show"), "drawn.png")
    File.write!(path, Base.decode64!(data))

    id = start!(s.pm)
    ctx = Ontic.Tools.Context.for_session(Repo.get!(Session, id))

    assert {:ok, result} =
             Ontic.Tools.call(ctx, "thread.show_image", %{"path" => path, "caption" => "Drawn"})

    view = page(conn, ~p"/chat/triage-pm")

    replay =
      replay!([
        %{event: "tool_started", call_id: "read-call", name: "Read", input: %{file_path: path}},
        %{
          event: "tool_updated",
          call_id: "read-call",
          status: "completed",
          content: [
            %{type: "image", source: %{type: "base64", media_type: "image/png", data: data}}
          ]
        },
        %{event: "tool_started", call_id: "show-call", name: "mcp__ontic__thread_show_image"},
        %{
          event: "tool_updated",
          call_id: "show-call",
          status: "completed",
          output: Jason.encode!(result)
        }
      ])

    say(view, "!replay #{replay}", "read-then-show")
    wait_for(view, "#entry-images-read-call figcaption")
    assert has_element?(view, "#entry-images-read-call figcaption", "Drawn")
    refute has_element?(view, "#entry-images-show-call")

    assert [_one] =
             view
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("[id^=entry-images-] img[loading=lazy]")
             |> Enum.to_list()
  end

  describe "a council in its parent's thread" do
    defp seat!(s, pm, cid, position, attrs) do
      template = Agents.get("helper")

      Ontic.Runtime.Records.create!(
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
            cwd: Ontic.Paths.workdir("triage"),
            status: :ended,
            end_reason: :idle,
            parent_session_id: pm.id,
            council_id: cid,
            council_topic: "the retry plan",
            council_position: position,
            council_outcome: :answered,
            started_at: DateTime.utc_now()
          },
          attrs
        )
      )
    end

    defp council_call(cid),
      do: %{
        call_id: "c-council",
        name: "mcp__ontic__helpers.council",
        input: %{"topic" => "the retry plan", "brief" => "Check it.", "members" => [%{}, %{}]},
        output: Jason.encode!(%{council_id: cid, topic: "the retry plan"})
      }

    @tag spec: "ontic.web.threads.req.council_card"
    @tag spec: "ontic.web.threads.req.helper_lines"
    test "the card stands where the call ran and keeps its members in view while the parent works",
         %{conn: conn, s: s} do
      pm = start!(s.pm)
      await_event(pm, {:session_started, _})
      view = page(conn, ~p"/chat/triage-pm")

      {:ok, %{council_id: cid, members: [a, b]} = answer} =
        Ontic.Tools.call(Ontic.ToolsHelpers.ctx(Repo.get!(Session, pm)), "helpers.council", %{
          "topic" => "the retry plan",
          "brief" => "!hang",
          "members" => [%{"harness" => "claude", "role" => "skeptic"}, %{"harness" => "codex"}]
        })

      file =
        replay!([
          %{
            event: "tool_started",
            call_id: "c-council",
            name: "mcp__ontic__helpers.council",
            input: %{"topic" => "the retry plan", "members" => [%{}, %{}]}
          },
          %{
            event: "tool_updated",
            call_id: "c-council",
            status: "completed",
            output: Jason.encode!(answer)
          }
        ])

      :ok = Runtime.send_message(pm, "m-council", "!replay #{file}\n!hang")
      card = "#entries #entry-council-" <> cid
      wait_for(view, card)

      # The parent's turn runs, so the work row's waits hide; the card keeps
      # each member, its mark and its running time in the thread.
      wait(fn -> :sys.get_state(view.pid).socket.assigns.working end)
      refute has_element?(view, "#helper-waits")
      assert has_element?(view, "#{card} [data-entry=council]", "Council on the retry plan")
      assert has_element?(view, "#{card} [data-lamp=live]", Presence.word(:working))
      assert has_element?(view, ~s(#seat-#{a.session_id} svg[data-harness="claude"]))
      assert has_element?(view, "#seat-#{a.session_id} b", "skeptic")
      assert has_element?(view, ~s(#seat-#{b.session_id} svg[data-harness="codex"]))
      assert has_element?(view, "#seat-#{a.session_id}-clock[phx-hook$=Clock]")
      refute has_element?(view, "#entries .md-prose")

      # A row opens the member in the drawer over the page; the thread's
      # columns keep their classes and the row lights.
      cols = view |> element("#thread-cols") |> render() |> LazyHTML.from_fragment()
      view |> element("#seat-" <> a.session_id) |> render_click()
      path = "/chat/triage-pm?council=#{cid}&member=#{a.session_id}"
      assert_patch(view, path)
      assert has_element?(view, "section#council-drawer[data-state=open][role=dialog]")
      refute has_element?(view, "#thread-body #council-drawer")
      assert has_element?(view, "#seat-#{a.session_id}[aria-current=true]")
      assert has_element?(view, "#council-answer-pending", "skeptic is still working.")

      assert view
             |> element("#thread-cols")
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.attribute("class") == LazyHTML.attribute(cols, "class")

      # A seat you end redraws the card without its clock; ?call= closes
      # the drawer.
      :ok = Runtime.end_session(b.session_id)
      wait_for(view, "#seat-#{b.session_id}-why", "You stopped it before it answered.")
      refute has_element?(view, "#seat-#{b.session_id}-clock")
      refute has_element?(view, "#seat-#{b.session_id}-failure")
      assert has_element?(view, "#seat-#{a.session_id}-clock")
      render_patch(view, "/chat/triage-pm?call=c-council")
      refute has_element?(view, "#council-drawer")
      refute has_element?(view, "#seat-#{a.session_id}[aria-current]")
    end

    @tag spec: "ontic.web.threads.req.council_reader"
    @tag spec: "ontic.web.threads.req.council_card"
    test "the drawer reads one member's answer at a time and switches between them", %{
      conn: conn,
      s: s
    } do
      cid = Ecto.UUID.generate()

      pm =
        Ontic.ToolsHelpers.session!(s.pm,
          status: :ended,
          end_reason: :idle,
          harness_session_id: "hs-pm",
          pointer: %{"id" => "hs-pm"},
          turn: 0
        )

      a = seat!(s, pm, cid, 0, %{council_role: "skeptic", pointer: %{"id" => "hs-a"}})
      b = seat!(s, pm, cid, 1, %{harness: :codex, model: "gpt-5.5", pointer: %{"id" => "hs-b"}})

      c =
        seat!(s, pm, cid, 2, %{
          harness: :codex,
          model: "gpt-5.5",
          end_reason: :crashed,
          council_outcome: :ended
        })

      other =
        seat!(s, pm, cid, 3, %{project_id: nil, domain: :personal, council_role: "unrelated"})

      said = fn text -> [%{message_id: "x", role: :assistant, text: text, tools: [], at: nil}] end

      FakeHarness.put_env(FakeHarness,
        histories: %{
          "hs-pm" => [
            %{message_id: "u-1", role: :user, text: "Ask a council.", tools: [], at: nil},
            %{message_id: "a-1", role: :assistant, text: "", at: nil, tools: [council_call(cid)]}
          ],
          "hs-a" => said.("**Keep** the cap at five."),
          "hs-b" => said.("Lower it to three.")
        }
      )

      view = page(conn, ~p"/chat/triage-pm")
      card = "#entry-council-" <> cid
      wait_for(view, card)
      assert has_element?(view, "#{card} [data-lamp=done]", "2 of 3 answered")
      assert has_element?(view, "#seat-#{b.id} .hero-check-micro")

      assert has_element?(view, "#seat-#{c.id}-failure", "It crashed before it answered.")

      assert has_element?(view, "#seat-#{c.id}-failure-diagnose")

      render_patch(view, "/chat/triage-pm?council=#{cid}&member=#{a.id}")
      render_async(view)
      assert has_element?(view, "#council-drawer-title", "Council on the retry plan")
      assert has_element?(view, "#council-members-#{a.id}[aria-checked=true]", "skeptic")

      # The switch wraps to more rows in a one-column head, so five seats or
      # long roles never push Close off the sheet.
      assert has_element?(view, "#council-drawer header.grid-cols-1 #council-members.flex-wrap")
      assert has_element?(view, ~s(#council-drawer-runs [data-slot=harness]), "Claude")
      assert has_element?(view, "#council-answer-#{a.id} strong", "Keep")
      assert has_element?(view, "#council-drawer-copy[data-copy='**Keep** the cap at five.']")

      assert has_element?(
               view,
               ~s(a#council-drawer-open[data-phx-link=patch][href="/chat/#{a.id}"]),
               "Open thread"
             )

      # Only the open member's answer is read: B's waits for its tap.
      assert Map.keys(:sys.get_state(view.pid).socket.assigns.council_answers) == [a.id]
      view |> element("#council-members-#{b.id}") |> render_click()
      assert_patch(view, "/chat/triage-pm?council=#{cid}&member=#{b.id}")
      render_async(view)
      assert has_element?(view, "#council-answer-#{b.id}", "Lower it to three.")
      assert has_element?(view, "#seat-#{b.id}[aria-current=true]")
      refute has_element?(view, "#seat-#{a.id}[aria-current]")

      render_patch(view, "/chat/triage-pm")
      view |> element("#entry-council-#{cid} h3 a") |> render_click()
      assert_patch(view, "/chat/triage-pm?council=#{cid}")
      refute has_element?(view, "#pane-#{other.id}")
      assert has_element?(view, "#pane-#{a.id} strong", "Keep")
      assert has_element?(view, "#pane-#{b.id}", "Lower it to three.")
      assert has_element?(view, "#pane-#{c.id}", "crashed")
      render_patch(view, "/chat/triage-pm?council=#{cid}&member=#{b.id}")

      # Escape and Close patch the thread back with nothing of the council left.
      assert has_element?(view, "#council-drawer[data-close*='/chat/triage-pm']")
      refute has_element?(view, "#council-drawer[data-close*='council=']")
      render_patch(view, "/chat/triage-pm")
      refute has_element?(view, "#council-drawer")
      refute has_element?(view, "#{card} [aria-current]")
    end

    @tag spec: "ontic.web.threads.req.council_reader"
    test "a council without a project only shows seats in its parent's domain", %{
      conn: conn,
      s: s
    } do
      cid = Ecto.UUID.generate()

      parent =
        Ontic.ToolsHelpers.session!(s.chief,
          project_id: nil,
          domain: :personal,
          status: :ended,
          end_reason: :idle,
          turn: 0
        )

      own = seat!(s, parent, cid, 0, %{domain: :personal, project_id: nil})
      other = seat!(s, parent, cid, 1, %{domain: :work, project_id: nil})
      view = page(conn, "/chat/chief-of-staff?council=#{cid}")
      assert has_element?(view, "#pane-#{own.id}")
      refute has_element?(view, "#pane-#{other.id}")
    end
  end

  @tag spec: "ontic.web.threads.req.restart"
  test "Session info shows only older versions and restarts on the next send", %{
    conn: conn,
    log: log
  } do
    %{agent: agent} = env_pm!()
    id = start!(agent)
    await_event(id, {:session_started, _})
    view = page(conn, ~p"/chat/#{env_slug()}")
    view |> element("#thread-info") |> render_click()

    assert has_element?(
             view,
             "#session-rotate[aria-label='Fresh session (keep memory)']",
             "Fresh session"
           )

    refute has_element?(view, "#restart-session")
    refute has_element?(view, "#session-version-notice")
    view |> element("#thread-info") |> render_click()

    {:ok, %{version: saved}} =
      Agents.update(:owner, agent, %{instructions: "New instructions"}, agent.version)

    view |> element("#thread-info") |> render_click()
    assert has_element?(view, "#session-version-notice", "Running version 1. Version 2 is saved.")
    view |> element("#session-rotate") |> render_click()
    await_status(id, :ended)
    wait_for(view, "#entry-sys-end-#{id}", "You handed this thread off")
    refute has_element?(view, "#session-version-notice")
    assert length(starts(log)) == 1
    say(view, "Continue", "after-restart")
    wait(fn -> length(starts(log)) == 2 end)

    # Stale "Your next message starts a fresh session..." notice clears once the new session attaches.
    refute has_element?(view, "#entry-sys-end-#{id}")
    next = List.last(starts(log))
    assert next["resume"] == nil
    assert Repo.get!(Session, next["session"]).agent_version_id == saved.id
  end
end
