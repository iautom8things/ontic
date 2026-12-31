defmodule OnticWeb.QuickActTest do
  # The orange count on a thread row opens a dialog over the page the owner
  # is on, which answers what waits there (ontic.web.shell.req.quick_act).
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.quick_act"

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{Agents, FleetStub, Holds, Ledger, Repo, ThreadGroups, ToolsHelpers}
  alias Ontic.Fleet.Remote
  alias Ontic.Holds.Hold
  alias Ontic.Runtime.Gate.Call
  alias OnticWeb.QuickAct

  @dialog "#shell-quick-act-sheet[role=dialog]"

  setup :register_and_log_in_owner

  setup do
    ToolsHelpers.clean_secrets(%{})
    ToolsHelpers.seed!()
    :ok
  end

  defp agent!(name) do
    u = System.unique_integer([:positive])

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "act-#{u}",
        name: name,
        kind: :chat,
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :ask
      })

    %{agent: agent, session: ToolsHelpers.session!(agent), slug: agent.slug}
  end

  defp row_of(%{agent: agent, session: session}),
    do: %{agent_id: agent.id, session_id: session.id, project_id: nil, turn: 1}

  defp decision!(at, topic) do
    {:ok, hold} =
      Holds.open_decision_ask(row_of(at), %{
        topic: topic,
        question: "Ship #{topic} now or wait?",
        recommendation: "Wait",
        options: [%{"label" => "Wait"}, %{"label" => "Ship now"}]
      })

    hold
  end

  defp tool!(at, command) do
    call = %Call{tool: "Bash", command: command, cwd: "/tmp"}
    {:ok, hold} = Holds.open_tool(row_of(at), call, :delete, "digest-" <> command)
    hold
  end

  defp insert!(at, attrs) do
    {:ok, {_change, hold}} =
      Ledger.transact({:system, :test}, "A hold", fn _change ->
        n = Repo.one(from h in Hold, select: coalesce(max(h.n), 0)) + 1
        ids = %{n: n, ref: Hold.ref(n), agent_id: at.agent.id, session_id: at.session.id}
        {:ok, Repo.insert!(struct!(Hold, Map.merge(ids, attrs)))}
      end)

    hold
  end

  defp count(at), do: "#act-thread-row-" <> at.slug
  defp status(hold), do: Repo.get!(Hold, hold.id).status

  defp open!(conn, at, path \\ "/settings") do
    {:ok, view, _html} = live(conn, path)
    view |> element(count(at)) |> render_click()
    assert has_element?(view, @dialog)
    view
  end

  test "the count answers a decision over another page and the dialog closes", %{conn: conn} do
    at = agent!("Release desk")
    hold = decision!(at, "the parser")
    {:ok, view, _html} = live(conn, "/settings")

    # A button beside the row's link, which still opens the thread.
    assert has_element?(view, ".o-triage-row > a#thread-row-#{at.slug}[href='/chat/#{at.slug}']")
    refute has_element?(view, "a #{count(at)}")
    assert has_element?(view, count(at) <> "[title='Act on 1 waiting item']", "1")
    assert has_element?(view, count(at) <> "[aria-label='Act on 1 waiting item: Release desk']")
    refute has_element?(view, @dialog)

    view |> element(count(at)) |> render_click()
    refute_redirected(view)
    card = "#{@dialog} #act-decision-ask-#{hold.ref}"
    assert has_element?(view, "#shell-quick-act-title", "Release desk")
    assert has_element?(view, card, "Ship the parser now or wait?")
    assert has_element?(view, card, "Recommended choice · Wait")
    refute has_element?(view, "#shell-quick-act-place")

    assert has_element?(
             view,
             "#shell-quick-act-open[href='/chat/#{at.slug}?item=#{hold.ref}']",
             "Open thread"
           )

    # The browser puts the words on the button they press.
    view
    |> element("#act-decision-ask-#{hold.ref}-opt-1")
    |> render_click(%{"note" => "After lunch"})

    assert %{status: :pending, answer: answer} = Repo.get!(Hold, hold.id)
    assert %{"choice" => "Ship now", "note" => "After lunch"} = answer
    refute has_element?(view, @dialog)
    assert has_element?(view, "#toast-info-text", "You chose Ship now, with your note.")

    # The ledger's notice of the change takes the count off the row.
    changed = fn ->
      send(view.pid, {:ledger_changed, %{change_id: Ecto.UUID.generate(), tables: ["holds"]}})
    end

    changed.()
    assert eventually(fn -> not has_element?(view, count(at)) end, 5_000)
    refute_redirected(view)

    # Undo opens the card again with the note, and the count is back.
    view |> element("#toast-info-undo") |> render_click()
    assert has_element?(view, card, "Ship the parser now or wait?")
    assert has_element?(view, "#act-decision-ask-#{hold.ref}-words[data-kept='After lunch']")
    refute has_element?(view, "#toast-info")
    assert Hold.asking?(Repo.get!(Hold, hold.id))
    changed.()
    assert eventually(fn -> has_element?(view, count(at), "1") end, 5_000)

    # The toast goes when the answer does.
    view |> element("#act-decision-ask-#{hold.ref}-opt-0") |> render_click()
    message = OnticWeb.Live.Shell.decision_flash("Wait", %{id: hold.id, open: "true"})
    send(view.pid, {:shell_decision_sent, message})
    refute has_element?(view, "#toast-info")
  end

  test "a decision's choices stand outside what scrolls and a long impact folds", %{conn: conn} do
    at = agent!("Release desk")

    {:ok, hold} =
      Holds.open_decision_ask(row_of(at), %{
        topic: "The bridge",
        question: "Merge it now?",
        impact: String.duplicate("Older installs wait. ", 20),
        options: [%{"label" => "Merge it"}, %{"label" => "Not yet"}]
      })

    view = open!(conn, at)
    id = "act-decision-ask-#{hold.ref}"

    for choice <- ~w(opt-0 opt-1 dismiss) do
      assert has_element?(view, "#shell-quick-act-choices ##{id}-#{choice}")
      refute has_element?(view, "#shell-quick-act-body ##{id}-#{choice}")
    end

    # A long note shows all of its words before the tap that sends it.
    assert has_element?(view, "#shell-quick-act-choices textarea##{id}-own.autosize")
    assert has_element?(view, "##{id}-impact-more[aria-expanded=false]", "More")

    # The workbench of the thread draws the same decision whole, with its choices in the card.
    {:ok, thread, _html} = live(conn, "/chat/" <> at.slug)
    card = open_item(thread, "#decision-ask-#{hold.ref}")
    assert has_element?(thread, "#{card} #{card}-opt-0")
    refute has_element?(thread, card <> "-impact-more")
  end

  test "a held call takes Approve and Deny, and each answer brings the next", %{conn: conn} do
    at = agent!("Cleaner")
    [first, second, third] = for path <- ~w(/a /b /c), do: tool!(at, "rm -rf " <> path)
    view = open!(conn, at)

    assert has_element?(view, "#shell-quick-act-place", "1 of 3")
    assert has_element?(view, "#act-hold-" <> first.ref, "rm -rf /a")
    refute has_element?(view, "#act-hold-" <> second.ref)

    # Next leaves the first one waiting; its answer goes to the one after.
    view |> element("#shell-quick-act-after") |> render_click()
    assert has_element?(view, "#shell-quick-act-place", "2 of 3")
    view |> element("#act-hold-#{second.ref}-approve") |> render_click()
    assert status(second) == :approved
    assert has_element?(view, "#shell-quick-act-place", "2 of 2")

    view |> element("#act-hold-#{third.ref}-deny") |> render_click()
    assert status(third) == :denied
    assert has_element?(view, "#act-hold-" <> first.ref)
    refute has_element?(view, "#shell-quick-act-place")

    # The last one, settled elsewhere, closes the dialog too.
    {:ok, _hold} = Holds.approve(:owner, first.id)
    Ontic.Attention.broadcast()
    assert eventually(fn -> not has_element?(view, @dialog) end, 5_000)
    assert has_element?(view, "#toast-info-text", "Nothing left to answer here.")
  end

  test "a question and a draft are answered in place", %{conn: conn} do
    at = agent!("Writer")

    question =
      insert!(at, %{
        kind: :question,
        tool: "AskUserQuestion",
        payload: %{
          "questions" => [
            %{"id" => "q", "question" => "Which color?", "options" => [], "other" => true}
          ]
        }
      })

    draft =
      insert!(at, %{
        kind: :draft,
        tool: "slack_post_message",
        target: "Zuri",
        payload: %{"kind" => "slack_message", "body" => "Hi Zuri."}
      })

    view = open!(conn, at)
    form = "#act-question-#{question.ref}-form"
    assert has_element?(view, form <> " textarea[name='words']")

    # Its session is gone, so Ontic withdraws it and the draft is next.
    view
    |> element(form)
    |> render_submit(%{"hold" => question.id, "note" => "Teal"})

    assert status(question) == :withdrawn
    refute has_element?(view, form)
    assert has_element?(view, "#act-signoff-" <> draft.ref, "Hi Zuri.")
    view |> element("#act-signoff-#{draft.ref}-deny") |> render_click()
    assert status(draft) == :denied
    refute has_element?(view, @dialog)
  end

  test "Escape and a tap outside send close, which leaves the item waiting", %{conn: conn} do
    at = agent!("Release desk")
    hold = decision!(at, "the parser")
    view = open!(conn, at)

    # The sheet's hook runs data-close on both (Surfaces.sheet/1).
    assert has_element?(view, @dialog <> "[data-close*='close'][data-trigger*='act-thread-row-']")
    view |> element("#shell-quick-act-close") |> render_click()
    refute has_element?(view, @dialog)
    assert status(hold) == :pending
    assert has_element?(view, count(at), "1")
  end

  test "over its own thread the page's card settles with the dialog's", %{conn: conn} do
    at = agent!("Release desk")
    hold = decision!(at, "the parser")
    view = open!(conn, at, "/chat/" <> at.slug)
    page = "#decision-ask-#{hold.ref}"
    assert eventually(fn -> has_element?(view, page <> "[data-status=pending]") end, 5_000)

    view |> element("#act-decision-ask-#{hold.ref}-dismiss") |> render_click()
    refute has_element?(view, @dialog)
    assert eventually(fn -> has_element?(view, page <> "[data-status=denied]") end, 5_000)
  end

  test "the chief's count and a folded group's gather every thread's holds", %{conn: conn} do
    [a, b] = for name <- ~w(Alpha Beta), do: agent!(name)
    [one, two] = [decision!(a, "one"), decision!(b, "two")]

    {:ok, view, _html} = live(conn, "/threads")
    view |> element("#act-threads-home") |> render_click()
    assert has_element?(view, "#shell-quick-act-title", "Alpha")
    assert has_element?(view, "#shell-quick-act-place", "1 of 2")
    assert has_element?(view, "#act-decision-ask-" <> one.ref)
    view |> element("#shell-quick-act-close") |> render_click()

    {:ok, group} = ThreadGroups.create("Pair", [{:agent, a.agent.id}, {:agent, b.agent.id}])
    {:ok, true} = ThreadGroups.toggle_collapsed(group.id)
    {:ok, view, _html} = live(conn, "/settings")
    view |> element("#thread-group-#{group.id}-waiting") |> render_click()
    assert has_element?(view, "#shell-quick-act-title", "Alpha")
    view |> element("#act-decision-ask-#{one.ref}-opt-0") |> render_click()
    assert has_element?(view, "#shell-quick-act-title", "Beta")
    assert has_element?(view, "#act-decision-ask-" <> two.ref)
  end

  test "another machine's row is answered there", %{conn: conn} do
    test = self()
    FleetStub.use_stub!()

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:posted, conn.request_path, Jason.decode!(body)})
      Req.Test.json(conn, %{"outcome" => "decided"})
    end)

    {:ok, view, _html} = live(conn, "/settings")
    view |> element("#act-peer-thread-annex--triage-pm") |> render_click()
    assert has_element?(view, "#shell-quick-act-place", "1 of 3")
    assert has_element?(view, "#shell-quick-act-open[href='/instances/annex/chat/triage-pm']")

    view |> element("#act-object-peer-annex--ask-h-7-allow-once") |> render_click()
    render_async(view)

    assert_receive {:posted, "/peer/v1/operator/approvals/ask/ask-h-7",
                    %{"decision" => "allow_once"}}

    assert has_element?(view, "#toast-info-text", "Allowed once on annex.")
    assert has_element?(view, "#shell-quick-act-place", "1 of 2")
    assert has_element?(view, "#act-object-peer-annex--hold-h-8", "rm -rf /srv/old-cases")
  end

  @tag spec: "ontic.attention.prod_card_short_name"
  test "a draft on a machine with an older release takes one tap here", %{conn: conn} do
    test = self()
    FleetStub.use_stub!()

    high = %{"high" => true, "short_name" => "1764838800.000100)"}
    snapshot = FleetStub.snapshot()
    draft = Enum.find(snapshot["waiting"], &(&1["id"] == "hold-h-9"))
    draft = update_in(draft["detail"]["signoff"], &Map.merge(&1, high))

    FleetStub.online!("annex", %{snapshot | "waiting" => [draft]}, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:posted, conn.request_path, Jason.decode!(body)})
      Req.Test.json(conn, %{"outcome" => "decided"})
    end)

    {:ok, view, _html} = live(conn, "/settings")
    view |> element("#act-peer-thread-annex--triage-pm") |> render_click()
    view |> element("#act-object-peer-annex--hold-h-9-approve") |> render_click()

    assert_receive {:posted, "/peer/v1/operator/approvals/draft/hold-h-9",
                    %{"decision" => "approve", "confirm" => "1764838800.000100)"}}
  end

  test "a peer's thread shows only what its own session raised", %{conn: conn} do
    FleetStub.use_stub!()
    snapshot = FleetStub.snapshot()
    [ask | _] = snapshot["waiting"]
    session = "0193a0a0-0000-7000-8000-0000000000b2"
    other = Map.merge(ask, %{"id" => "ask-h-20", "session_id" => session})
    loose = Map.merge(ask, %{"id" => "ask-h-21", "session_id" => nil})

    # A project thread wears its PM's name.
    thread = %{
      "slug" => "0193a0a0-0000-7000-8000-0000000000c3",
      "name" => "Triage PM",
      "session_id" => session,
      "presence" => "working"
    }

    FleetStub.online!("annex", %{
      snapshot
      | "waiting" => snapshot["waiting"] ++ [other, loose],
        "agents" => [thread | snapshot["agents"]]
    })

    {:ok, view, _html} = live(conn, "/settings")
    view |> element("#act-peer-thread-annex--#{thread["slug"]}") |> render_click()
    assert has_element?(view, "#{@dialog} #act-object-peer-annex--ask-h-7")
    refute has_element?(view, "#shell-quick-act-place")
    # The one that names no thread and no session is on Home alone, whoever it names.
    refute has_element?(view, "#shell-quick-act-more", "more")
    assert has_element?(view, "#{@dialog} [phx-value-row='peer-annex--ask-h-20']")
    refute has_element?(view, "#{@dialog} [phx-value-row='peer-annex--ask-h-7']")

    view |> element("#shell-quick-act-close") |> render_click()
    view |> element("#act-peer-thread-annex--triage-pm") |> render_click()
    assert has_element?(view, "#shell-quick-act-place", "1 of 3")
    assert has_element?(view, "#{@dialog} [phx-value-row='peer-annex--ask-h-7']")
  end

  test "only the item in view takes an answer, and only one its card offers", %{conn: conn} do
    at = agent!("Release desk")
    decision = decision!(at, "the parser")
    call = tool!(at, "rm -rf /a")
    {:ok, view, _html} = live(conn, "/settings")
    send_event = &(view |> with_target("#shell-quick-act") |> render_click(&1, &2))

    # Closed, it takes nothing.
    send_event.("approve", %{"hold" => call.id})
    send_event.("answer_decision_ask", %{"id" => decision.id, "choice" => "Wait"})
    assert {status(decision), status(call)} == {:pending, :pending}

    # Open on the decision: not the call behind it, no choice it does not
    # list and no action of another kind.
    view |> element(count(at)) |> render_click()
    send_event.("approve", %{"hold" => call.id})
    assert has_element?(view, "#toast-info-text", "This changed before your tap.")
    send_event.("answer_decision_ask", %{"id" => decision.id, "choice" => "Never"})
    send_event.("approve_hold", %{"id" => decision.id})
    send_event.("allow_session", %{"hold" => decision.id})
    send_event.("att_signoff", %{"hold" => decision.ref})
    assert {status(decision), status(call)} == {:pending, :pending}

    view |> element("#shell-quick-act-after") |> render_click()
    send_event.("answer_decision_ask", %{"id" => decision.id, "choice" => "Wait"})
    send_event.("deny_hold", %{"id" => call.id})
    assert {status(decision), status(call)} == {:pending, :pending}
    send_event.("approve", %{"hold" => call.id})
    assert {status(decision), status(call)} == {:pending, :approved}
  end

  @tag spec: "ontic.web.shell.req.question_line"
  test "another agent's question shows above the message field and is answered there", %{
    conn: conn
  } do
    [here, desk] = [agent!("Triage"), agent!("Release desk")]
    own = decision!(here, "the own one")
    older = decision!(desk, "the parser")
    {:ok, view, _html} = live(conn, "/chat/" <> here.slug)

    line = &"#question-line [data-question='#{&1.id}']"
    refute has_element?(view, line.(own))
    assert has_element?(view, line.(older), "Release desk")

    # One asked while the thread is open leads.
    newer = decision!(desk, "the docs")
    send(view.pid, {:ledger_changed, %{change_id: Ecto.UUID.generate(), tables: ["holds"]}})

    assert eventually(
             fn -> has_element?(view, line.(newer), "Ship the docs now or wait?") end,
             2_000
           )

    assert has_element?(view, "#question-line > :first-child[data-question='#{newer.id}']")

    # Answer opens that question alone, though another one waits.
    view |> element(line.(newer) <> " button", "Answer") |> render_click()
    assert has_element?(view, @dialog, "Ship the docs now or wait?")
    refute has_element?(view, "#shell-quick-act-place")

    view
    |> with_target("#shell-quick-act")
    |> render_click("answer_decision_ask", %{"id" => newer.id, "choice" => "Wait"})

    refute has_element?(view, @dialog)
    assert [true, false] = for(hold <- [newer, older], do: Hold.answered?(Repo.reload!(hold)))
    send(view.pid, {:ledger_changed, %{change_id: Ecto.UUID.generate(), tables: ["holds"]}})
    assert eventually(fn -> not has_element?(view, line.(newer)) end, 2_000)
    assert has_element?(view, line.(older))
  end

  test "a row is named by what its thread is" do
    assert QuickAct.token(OnticWeb.Rail.home_row(3)) == "home"
    # An agent may be called home. It is not the page.
    assert QuickAct.token(%{slug: "home"}) == "chat:home"
    assert QuickAct.token(%{slug: "pm", ref: nil}) == "chat:pm"
    assert QuickAct.token(%{slug: "id", ref: nil, thread_id: "id"}) == "thread:id"
    assert QuickAct.token(%{slug: "bw-1", ref: "bw-1"}) == "worker:bw-1"
    assert QuickAct.token(%{slug: "annex--pm", instance: "annex"}) == "peer:annex--pm"
    assert QuickAct.token(%{slug: "peer:annex--pm", instance: "annex"}) == "peer:annex--pm"
  end

  ## Every kind that waits (a count above 0 opens as many cards, each with its buttons)

  # A kind that is new fails the two tests below until it stands in one of these lists: what a
  # thread waits on itself, which its row counts, and what waits on Home alone.
  @held ~w(ask tool question decision_ask draft routine_proposal)a
  @home_holds ~w(cross_domain field_change)a
  @home_items ~w(report conflict proposal digest hold quota_turn agent_changed handover_step
                 grade_run unguarded_session protocol_drift message_loop)a
  @home_linked ~w(field_change cross_domain card report digest conflict proposal agent_changed
                  note handover bw quota update_approval update_failed stuck_session failed_routine
                  paused_watch failed_command command_result errored_pr_watch
                  failed_commitment pm_proposal eval_change)a

  @payloads %{
    ask: %{"command" => "git push", "cwd" => "/srv", "offers" => []},
    tool: %{"command" => "rm -rf /srv/old", "cwd" => "/srv"},
    question: %{
      "questions" => [%{"id" => "q", "question" => "Which?", "options" => [], "other" => true}]
    },
    decision_ask: %{
      "topic" => "Parser",
      "question" => "Ship it?",
      "options" => [%{"label" => "Yes"}, %{"label" => "No"}]
    },
    draft: %{"kind" => "slack_message", "body" => "Hi Zuri."},
    routine_proposal: %{
      "name" => "Tidy",
      "prompt" => "Tidy the inbox.",
      "schedule" => "0 9 * * *",
      "timezone" => "Etc/UTC"
    }
  }

  defp hold_all!(at, kinds) do
    for kind <- kinds do
      insert!(at, %{
        kind: kind,
        tool: "Bash",
        target: "Zuri",
        class: if(kind == :tool, do: :delete),
        payload: @payloads[kind] || %{}
      })
    end
  end

  defp item!(kind, attrs) do
    {:ok, {_change, item}} =
      Ledger.transact({:system, :test}, "An item", fn _change ->
        attrs = Map.merge(%{kind: kind, summary: "A #{kind}"}, attrs)
        {:ok, Ontic.Pending.open!({:system, :test}, attrs)}
      end)

    item
  end

  # Steps through the open dialog and answers the ids of its cards. Each has a button.
  defp cards(view, total) do
    for place <- 1..total do
      if total > 1,
        do: assert(has_element?(view, "#shell-quick-act-place", "#{place} of #{total}"))

      assert has_button?(view), "card #{place} of #{total} has no button"
      if place < total, do: view |> element("#shell-quick-act-after") |> render_click()
    end

    refute has_element?(view, "#{@dialog} #shell-quick-act-after:not([disabled])")
  end

  defp has_button?(view) do
    has_element?(view, "#{@dialog} button[id^='act-']:not([disabled])") or
      has_element?(view, "#{@dialog} [id^='act-'] button:not([disabled])")
  end

  test "every kind here counts on its thread with a card, or on Home alone", %{conn: conn} do
    assert Enum.sort(@held ++ @home_holds) == Enum.sort(Ecto.Enum.values(Hold, :kind))
    assert Enum.sort(@home_items ++ [:thread_move]) == Enum.sort(Ontic.Pending.Item.kinds())
    assert Enum.sort(@held) == Enum.sort(Ontic.Agents.Presence.hold_kinds())

    [asks, quiet] = [agent!("Asks"), agent!("Quiet")]
    hold_all!(asks, @held)
    hold_all!(quiet, @home_holds)
    refs = %{"session_id" => quiet.session.id}

    for kind <- [:report, :digest, :agent_changed],
        do: item!(kind, %{agent_id: quiet.agent.id, refs: refs})

    view = open!(conn, asks)
    assert has_element?(view, count(asks), "#{length(@held)}")
    refute has_element?(view, count(quiet))
    cards(view, length(@held))
  end

  test "an ask to move a thread into a project is answered from its count", %{conn: conn} do
    {:ok, project} =
      Ontic.Projects.create(:owner, %{name: "Harbor", slug: "harbor", domain: :personal})

    {:ok, _lead} = Ontic.Projects.Lead.ensure(:owner, project)

    [stays, goes] =
      for title <- ["Stays", "Goes"] do
        attrs = %{title: title, harness: "claude", profile: "personal"}
        {:ok, thread} = Ontic.Threads.create_standalone(attrs, by: :owner)
        {:ok, _item} = Ontic.Threads.Move.propose(:owner, thread, "harbor", "It is harbor work.")
        thread
      end

    {:ok, view, _html} = live(conn, "/settings")

    for {thread, button} <- [{stays, "stay"}, {goes, "accept"}] do
      [item] = Ontic.Threads.Move.open(thread.id)
      view |> element("#act-thread-row-" <> thread.id) |> render_click()
      cards(view, 1)
      view |> element("#act-move-#{item.id}-#{button}") |> render_click()
      refute has_element?(view, @dialog)
      assert Ontic.Threads.Move.open(thread.id) == []
    end

    assert Ontic.Threads.get(stays.id).project_id == nil
    assert Ontic.Threads.get(goes.id).project_id == project.id
  end

  test "every kind of a linked machine counts on its thread with a card, or on Home alone", %{
    conn: conn
  } do
    linked = Enum.map(@held, &if(&1 == :tool, do: :tool_hold, else: &1))
    assert Enum.sort(linked ++ @home_linked) == Enum.sort(Remote.kinds())
    assert Enum.sort(linked) == Enum.sort(Remote.thread_kinds())

    [asks, quiet, chief] =
      for slug <- ~w(asks quiet chief-of-staff),
          do: %{
            "slug" => slug,
            "name" => slug,
            "session_id" => "s-" <> slug,
            "presence" => "idle"
          }

    held =
      for kind <- @held do
        type = if kind == :tool, do: "tool_hold", else: "#{kind}"
        ref = "h-#{kind}"
        hold = %{"ref" => ref, "kind" => "#{kind}", "tool" => "Bash", "target" => "Zuri"}

        detail = %{
          "hold" =>
            Map.merge(hold, %{
              "payload" => @payloads[kind],
              "inserted_at" => "2026-12-09T09:00:00Z"
            })
        }

        detail =
          if kind == :draft,
            do:
              Map.put(detail, "signoff", %{"facts" => [], "approve" => "Approve", "notices" => []}),
            else: detail

        waiting(ref, type, "asks", detail)
      end

    # These name the quiet thread and its session, and the chief of staff alone.
    home = for kind <- @home_linked, do: waiting("i-#{kind}", "#{kind}", "quiet", %{})

    loose =
      for kind <- @home_linked ++ linked do
        "l-#{kind}"
        |> waiting("#{kind}", nil, %{})
        |> Map.merge(%{"who" => "chief-of-staff", "session_id" => nil})
      end

    FleetStub.use_stub!()

    FleetStub.online!("annex", %{
      FleetStub.snapshot()
      | "agents" => [asks, quiet, chief],
        "workers" => [],
        "waiting" => held ++ home ++ loose
    })

    n = length(@held)

    assert [{"asks", :waiting, ^n}, {"quiet", :idle, 0}, {"chief-of-staff", :idle, 0}] =
             for(a <- Remote.agents(), do: {a.slug, a.presence, a.waiting})

    {:ok, view, _html} = live(conn, "/settings")
    refute has_element?(view, "#act-peer-thread-annex--quiet")
    refute has_element?(view, "#act-peer-thread-annex--chief-of-staff")
    view |> element("#act-peer-thread-annex--asks") |> render_click()
    cards(view, n)
  end

  defp waiting(id, kind, slug, detail) do
    %{
      "id" => id,
      "group" => "decide",
      "kind" => kind,
      "source" => "ontic",
      "title" => "Something " <> id,
      "who" => slug,
      "thread" => slug,
      "session_id" => slug && "s-" <> slug,
      "at" => "2026-12-09T09:00:00Z",
      "detail" => detail,
      "digest" => Remote.digest(detail)
    }
  end

  test "Home's count opens a card with buttons, or Home", %{conn: conn} do
    quiet = agent!("Quiet")
    for item <- Repo.all(Ontic.Pending.Item), do: Ontic.Pending.settle(:owner, item.id, "Done")

    for kind <- @home_items ++ [:thread_move] do
      item = item!(kind, %{agent_id: quiet.agent.id, refs: %{"session_id" => quiet.session.id}})
      home_opens(conn, kind)
      {:ok, _item} = Ontic.Pending.settle(:owner, item.id, "Done")
    end

    FleetStub.use_stub!()
    items = for kind <- @home_linked, do: waiting("i-#{kind}", "#{kind}", nil, %{})
    FleetStub.online!("annex", %{"waiting" => items, "agents" => [], "workers" => []})

    for item <- items do
      Ontic.Fleet.Store.update("annex", &put_in(&1.snapshot["waiting"], [item]))
      home_opens(conn, item["kind"])
    end
  end

  defp home_opens(conn, kind) do
    {:ok, view, _html} = live(conn, "/settings")

    if has_element?(view, "#act-nav-home") do
      case view |> element("#act-nav-home") |> render_click() do
        {:error, {:live_redirect, %{to: "/"}}} -> :ok
        _html -> assert has_button?(view), "Home's count opened no button for #{kind}"
      end
    end
  end

  test "the dialog offers no way to the thread it lies over", %{conn: conn} do
    at = agent!("Release desk")
    tool!(at, "rm -rf /a")
    view = open!(conn, at)
    assert has_element?(view, "#shell-quick-act-open", "Open thread")
    view = open!(conn, at, "/chat/" <> at.slug)
    refute has_element?(view, "#shell-quick-act-open")

    FleetStub.use_stub!()
    FleetStub.online!("annex", FleetStub.snapshot())
    {:ok, view, _html} = live(conn, "/instances/annex/chat/triage-pm")
    view |> element("#act-peer-thread-annex--triage-pm") |> render_click()
    assert has_element?(view, @dialog)
    refute has_element?(view, "#shell-quick-act-open")
  end

  test "a card of Home offers Open Home on every page but Home", %{conn: conn} do
    {:ok, _} =
      Ledger.transact({:system, :test}, "Propose a kind", fn _change ->
        attrs = %{
          kind: :proposal,
          summary: "New kind: supplier",
          refs: %{"kind_key" => "supplier"}
        }

        {:ok, Ontic.Pending.open!({:system, :test}, attrs)}
      end)

    for {page, offered?} <- [{"/settings", true}, {"/", false}] do
      {:ok, view, _html} = live(conn, page)
      view |> element("#act-nav-home") |> render_click()
      assert has_element?(view, @dialog, "New kind: supplier")
      assert has_element?(view, "#shell-quick-act-open", "Open Home") == offered?
    end
  end

  defp snooze!(view, pick) do
    view |> element("#shell-snooze-#{pick}") |> render_click()
    holds_changed(view)
  end

  # What the change listener, which tests run without, tells every page.
  defp holds_changed(view),
    do: send(view.pid, {:ledger_changed, %{change_id: Ecto.UUID.generate(), tables: ["holds"]}})

  # What the listener of the .Snooze hook sends for a button.
  defp snooze_menu!(view, button) do
    [tokens] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(button)
      |> LazyHTML.attribute("data-snooze")

    params = %{"tokens" => String.split(tokens), "x" => 10, "y" => 10, "opener" => "x"}
    view |> with_target("#shell-snooze") |> render_hook("open", params)
  end

  @tag spec: "ontic.web.shell.req.snooze_waiting"
  test "Snooze all takes a thread's questions out of the way, with one Undo", %{conn: conn} do
    at = agent!("Release desk")
    holds = [decision!(at, "the parser"), tool!(at, "rm -rf /tmp/old")]
    view = open!(conn, at)

    snooze_menu!(view, "#shell-quick-act-snooze-all")
    assert has_element?(view, "#shell-snooze-tomorrow", "Tomorrow at")
    snooze!(view, "hour")
    assert Enum.all?(holds, &Hold.snoozed?(Repo.reload!(&1)))
    assert eventually(fn -> not has_element?(view, count(at)) end, 2_000)
    refute has_element?(view, @dialog)

    assert has_element?(view, "#toast-info-text", "Snoozed until")
    view |> element("#toast-info-undo") |> render_click()
    holds_changed(view)
    assert eventually(fn -> has_element?(view, count(at), "2") end, 2_000)
    refute Enum.any?(holds, &Hold.snoozed?(Repo.reload!(&1)))
  end

  @tag spec: "ontic.web.shell.req.snooze_waiting"
  test "Home lists what is snoozed, opens one to read it and brings it back", %{conn: conn} do
    at = agent!("Release desk")
    hold = decision!(at, "the parser")
    {:ok, view, _html} = live(conn, "/")
    refute has_element?(view, "#waiting-snoozed")
    snooze_menu!(view, "#object-decision-#{hold.ref}-snooze")
    snooze!(view, "half_hour")

    row = "#snoozed-decision-#{hold.ref}"
    assert eventually(fn -> has_element?(view, "#waiting-snoozed", "1 snoozed") end, 2_000)
    refute has_element?(view, "#object-decision-#{hold.ref}")

    view |> element(row <> "-open") |> render_click()
    assert has_element?(view, "#shell-quick-act-title", "Release desk")
    card = "#{@dialog} #act-decision-ask-#{hold.ref}"
    assert has_element?(view, card <> "[data-status=snoozed]", "Ship the parser now or wait?")
    refute has_element?(view, card <> "[data-folded]")
    assert Hold.snoozed?(Repo.reload!(hold))
    view |> element("#shell-quick-act-close") |> render_click()

    view |> element(row <> "-back") |> render_click()
    holds_changed(view)
    # Its number stands on the card, without a machine's name since it waits here.
    assert eventually(
             fn -> has_element?(view, "#object-decision-#{hold.ref} b", ~r/ #{hold.ref}\s*$/) end,
             2_000
           )

    refute has_element?(view, "#waiting-snoozed")
  end

  @tag spec: "ontic.web.shell.req.snooze_waiting"
  test "another machine's question is snoozed there", %{conn: conn} do
    test = self()
    FleetStub.use_stub!()
    can = &Map.put(&1 || %{}, "snooze", true)
    {_was, snapshot} = Map.get_and_update(FleetStub.snapshot(), "capabilities", &{&1, can.(&1)})

    FleetStub.online!("annex", snapshot, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:posted, conn.request_path, Jason.decode!(body)})
      Req.Test.json(conn, %{"outcome" => "decided"})
    end)

    {:ok, view, _html} = live(conn, "/settings")
    view |> element("#act-peer-thread-annex--triage-pm") |> render_click()
    snooze_menu!(view, "#act-object-peer-annex--ask-h-7-snooze")
    snooze!(view, "hour")
    render_async(view)

    assert_receive {:posted, "/peer/v1/operator/approvals/ask/ask-h-7",
                    %{"decision" => "snooze", "until" => until}}

    assert {:ok, until, 0} = DateTime.from_iso8601(until)
    assert DateTime.after?(until, DateTime.utc_now())
    assert has_element?(view, "#toast-info-undo")
  end

  @tag spec: "ontic.web.shell.req.snooze_waiting"
  test "a machine on an older release is offered no Snooze", %{conn: conn} do
    FleetStub.use_stub!()
    FleetStub.online!("annex", Map.put(FleetStub.snapshot(), "protocol_version", nil))
    {:ok, view, _html} = live(conn, "/settings")
    view |> element("#act-peer-thread-annex--triage-pm") |> render_click()
    assert has_element?(view, "#act-object-peer-annex--ask-h-7")
    refute has_element?(view, "#{@dialog} [data-snooze]")
  end

  test "a count that is settled by the time of the tap opens nothing", %{conn: conn} do
    at = agent!("Cleaner")
    hold = tool!(at, "rm -rf /a")
    {:ok, view, _html} = live(conn, "/settings")
    {:ok, _hold} = Holds.deny(:owner, hold.id)

    view
    |> with_target("#shell-quick-act")
    |> render_click("open", %{"rows" => ["chat:" <> at.slug], "from" => "x"})

    refute has_element?(view, @dialog)
    assert has_element?(view, "#toast-info-text", "Nothing waits there now.")
  end
end
