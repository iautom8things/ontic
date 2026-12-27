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

    view |> element("#shell-quick-act-note-form") |> render_change(%{"note" => "After lunch"})
    view |> element("#act-decision-ask-#{hold.ref}-opt-1") |> render_click()

    assert %{status: :approved, payload: %{"decision" => decision}} = Repo.get!(Hold, hold.id)
    assert %{"choice" => "Ship now", "note" => "After lunch"} = decision
    refute has_element?(view, @dialog)
    assert has_element?(view, "#toast-info-text", "Decision recorded: Ship now.")

    # The ledger's notice of the change takes the count off the row.
    send(view.pid, {:ledger_changed, %{change_id: Ecto.UUID.generate(), tables: ["holds"]}})
    assert eventually(fn -> not has_element?(view, count(at)) end, 5_000)
    refute_redirected(view)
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

    assert has_element?(view, "label[for=shell-quick-act-note]", "Add a note")
    assert has_element?(view, "##{id}-impact-more[aria-expanded=false]", "More")

    # The thread draws the same decision whole, with its choices in the card.
    {:ok, thread, _html} = live(conn, "/chat/" <> at.slug)
    choice = "#decision-ask-#{hold.ref} #decision-ask-#{hold.ref}-opt-0"
    assert eventually(fn -> has_element?(thread, choice) end, 5_000)
    refute has_element?(thread, "#decision-ask-#{hold.ref}-impact-more")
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
    assert has_element?(view, form <> " input[name='answers[0][other]']")

    # Its session is gone, so Ontic withdraws it and the draft is next.
    view
    |> element(form)
    |> render_submit(%{"hold" => question.id, "answers" => %{"0" => %{"other" => "Teal"}}})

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
    assert has_element?(view, "#shell-quick-act-more", "1 more in the thread")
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
    assert {status(newer), status(older)} == {:approved, :pending}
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
end
