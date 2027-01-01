defmodule OnticWeb.ThreadPanelTest do
  # What waits in a thread is one line there, and its card opens beside it.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.threads.req.workbench"

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{Agents, FleetStub, Holds, ToolsHelpers}
  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.Runtime.Gate.Call

  @open "#thread-workbench[data-state=open]"
  @shown ".o-workbench-item:not([hidden])"

  setup :register_and_log_in_owner

  setup do
    ToolsHelpers.clean_secrets(%{})
    ToolsHelpers.seed!()
    agent = Agents.get("triage-pm")
    %{at: %{agent: agent, session: ToolsHelpers.session!(agent)}}
  end

  defp owner(at),
    do: %{agent_id: at.agent.id, session_id: at.session.id, project_id: nil, turn: 1}

  defp decision!(at, topic) do
    {:ok, hold} =
      Holds.open_decision_ask(owner(at), %{
        topic: topic,
        question: "- **Ship** #{topic} now?",
        options: [%{"label" => "Wait"}, %{"label" => "Ship now"}]
      })

    hold
  end

  defp decide!(hold) do
    {:ok, _kept} = Holds.answer_decision(hold.id, "Ship now")
    {:ok, _sent} = Holds.send_answer(hold.id, DateTime.add(DateTime.utc_now(), 60))
    hold
  end

  defp tool!(at, command) do
    call = %Call{tool: "Bash", command: command, cwd: "/tmp"}
    {:ok, hold} = Holds.open_tool(owner(at), call, :delete, "digest-" <> command)
    hold
  end

  defp thread!(conn, path \\ ~p"/chat/triage-pm") do
    {:ok, view, _html} = live(conn, path)
    wait_for(view, "#entries[data-thread-ready=true]")
    view
  end

  defp wait_for(view, selector, text \\ nil),
    do: assert(eventually(fn -> has_element?(view, selector, text) end, 5_000), selector)

  defp press(view, id), do: view |> element(id) |> render_click()

  test "a waiting thing is one line, and its card opens beside the thread", %{conn: conn, at: at} do
    hold = decision!(at, "The bridge")
    view = thread!(conn)
    marker = "#entries #decision-ask-#{hold.ref}"

    wait_for(view, marker <> "[data-status=pending][data-pill='Decide The bridge']", "Your call")
    assert has_element?(view, marker, "Ship The bridge now?")
    refute has_element?(view, marker, "**")
    refute has_element?(view, marker <> "-opt-0")
    assert has_element?(view, "#workbench-toggle[aria-expanded=false]", "1")
    assert has_element?(view, "#thread[data-workbench]:not([data-inspector-open])")
    assert has_element?(view, "#thread-workbench[data-state=closed][inert]")

    card = open_item(view, "#decision-ask-#{hold.ref}")
    assert has_element?(view, "#{@open}:not([inert]) #{@shown} #{card}-opt-1", "Ship now")
    assert has_element?(view, "#{card}-chat", "Ask about this")
    assert has_element?(view, "#thread[data-workbench-open]:not([data-inspector-open])")
    # The list has more than what waits, so there is a way back to it from the only item too.
    assert has_element?(view, "#workbench-back")

    press(view, card <> "-opt-1")
    wait_for(view, marker <> "[data-status=answered]", "You chose Ship now.")
    assert has_element?(view, "#{@shown} #{card}-answered-undo", "Undo")

    press(view, card <> "-answered-undo")
    send(view.pid, {:ledger_changed, %{change_id: Ecto.UUID.generate(), tables: ["holds"]}})
    wait_for(view, marker <> "[data-status=pending]", "Your call")
  end

  test "an answered row stays in its place, and the next one is a tap away", %{conn: conn, at: at} do
    [one, two, three] = for topic <- ~w(One Two Three), do: decision!(at, topic)
    view = thread!(conn)
    wait_for(view, "#decision-ask-#{three.ref}")

    press(view, "#workbench-toggle")
    order = "#workbench-rows > li"
    assert has_element?(view, "#{order}:nth-child(1)", "One")
    assert has_element?(view, "#{order}:nth-child(3)", "Three")

    press(view, "#workbench-row-#{two.id}")
    assert has_element?(view, "#workbench-place", ~r"2 / 3")
    refute has_element?(view, "#workbench-next")
    press(view, "#wb-decision-ask-#{two.ref}-opt-0")

    # It does not go on by itself.
    assert has_element?(view, "#{@shown} #wb-decision-ask-#{two.ref}[data-status=answered]")
    press(view, "#workbench-next")
    assert has_element?(view, "#{@shown} #wb-decision-ask-#{three.ref}")
    # The card left behind is still there, with what was typed in it.
    assert has_element?(view, ".o-workbench-item[hidden] #wb-decision-ask-#{two.ref}")

    press(view, "#workbench-back")
    assert has_element?(view, "#{order}:nth-child(2)", "Answered")
    press(view, "#workbench-reset")
    assert has_element?(view, "#{order}:nth-child(2)", "Three")
    refute has_element?(view, "#workbench-earlier-rows")
    press(view, "#workbench-earlier")
    assert has_element?(view, "#workbench-earlier-rows", "Two")

    # Closed it keeps the card, and opened again it shows what waits.
    press(view, "#workbench-row-#{one.id}")
    render_hook(view, "close_workbench", %{})
    assert has_element?(view, "#thread-workbench[data-state=closed] #wb-decision-ask-#{one.ref}")
    press(view, "#workbench-toggle")
    assert has_element?(view, "#{order}:nth-child(1)", "One")
    refute has_element?(view, "#{order}:nth-child(3)")
  end

  test "the pill opens what waits longest, and says when that is nothing", %{conn: conn, at: at} do
    view = thread!(conn)
    pill = element(view, "#composer-dock #ask-pill")
    render_hook(pill, "open_workbench", %{"id" => "oldest"})
    assert_reply(view, %{open: false})
    refute has_element?(view, @open)

    first = tool!(at, "rm -rf /a")
    decision!(at, "Later")
    render_hook(pill, "open_workbench", %{"id" => "oldest"})
    assert_reply(view, %{open: true})
    assert has_element?(view, "#{@open} #{@shown} #wb-hold-#{first.ref}-approve")
  end

  @under "#{@open}[data-under][inert]"

  @tag spec: "ontic.web.threads.req.workbench_place"
  test "with no room for both Logs takes its place, and its tab brings it back",
       %{conn: conn, at: at} do
    hold = decision!(at, "The bridge")
    decision!(at, "The road")
    view = thread!(conn)
    open_item(view, "#decision-ask-#{hold.ref}")
    assert has_element?(view, "#panel-tabs-work[aria-checked=true]", ~r"Workbench\s+2\s+waiting")

    press(view, "#panel-tabs-logs")
    assert has_element?(view, "#thread-inspector")
    assert has_element?(view, "#panel-tabs-logs[aria-checked=true]")
    assert has_element?(view, "#{@under} #{@shown} #wb-decision-ask-#{hold.ref}")
    assert has_element?(view, "#panel-tabs-work", ~r"Workbench\s+2\s+waiting")

    # It is on the item they left, not on the list.
    press(view, "#panel-tabs-work")
    refute has_element?(view, "#thread-inspector")
    assert has_element?(view, "#{@open}:not([inert]) #{@shown} #wb-decision-ask-#{hold.ref}")

    # Another way in brings it back too.
    render_click(view, "toggle_inspector")
    press(view, "#inspector-close")
    assert has_element?(view, "#{@open}:not([inert])")
  end

  @tag spec: "ontic.web.threads.req.panel_tabs"
  test "over the thread the tabs lead from one to the other, also from a closed workbench",
       %{conn: conn} do
    view = thread!(conn)
    render_hook(view, "workbench_room", %{"room" => "over"})
    refute has_element?(view, ".o-panel-bar")

    render_click(view, "toggle_inspector")
    assert has_element?(view, ".o-panel-bar[data-covers] #panel-tabs-logs[aria-checked=true]")
    refute has_element?(view, @open)

    press(view, "#panel-tabs-work")
    refute has_element?(view, "#thread-inspector")
    assert has_element?(view, "#{@open}:not([inert])")

    press(view, "#panel-tabs-logs")
    assert has_element?(view, "#thread-inspector")
    press(view, "#inspector-close")
    refute has_element?(view, "#thread-inspector")
  end

  @tag spec: ["ontic.web.threads.req.panel_decisions", "ontic.web.threads.req.panel_tabs"]
  test "Decisions has what waits and all that was answered, and each tab keeps what is open",
       %{conn: conn, at: at} do
    old = for n <- 1..32, do: at |> decision!("Old #{n}") |> decide!()
    allowed = tool!(at, "ls")
    waits = decision!(at, "The bridge")
    decision!(at, "The road")
    view = thread!(conn)
    render_hook(view, "workbench_room", %{"room" => "one"})
    assert has_element?(view, "#panel-tabs-decisions [data-dot]", "waiting")
    refute has_element?(view, "#panel-decisions")

    press(view, "#panel-tabs-work")
    press(view, "#workbench-row-#{allowed.id}")
    press(view, "#panel-tabs-decisions")
    assert has_element?(view, "#panel-tabs-decisions[aria-checked=true]")
    assert has_element?(view, "#decision-asks #workbench-row-#{waits.id}", "Your call")
    refute has_element?(view, "#decision-asks", "ls")
    refute has_element?(view, "#workbench-rows")
    render_async(view)

    # The newest 30 first, then the rest.
    rows = "#decision-rows > li"
    assert has_element?(view, "#{rows}:nth-child(1)", "Old 32")
    assert has_element?(view, "#{rows}:nth-child(30)", "Old 3")
    refute has_element?(view, "#{rows}:nth-child(31)")
    press(view, "#decisions-more")
    render_async(view)
    assert has_element?(view, "#{rows}:nth-child(32)", "Old 1")
    refute has_element?(view, "#decisions-more")

    # One opens whole, with the question and the answer.
    first = hd(old)
    press(view, "#workbench-row-#{first.id}")
    card = "#wb-decision-ask-#{first.ref}"
    assert has_element?(view, "#{@open} #{@shown} #{card}", "Your choice")
    assert has_element?(view, "#workbench-back", "All decisions")
    assert has_element?(view, "#workbench-place", ~r"32 / 32")

    # The other tabs lead away and back to it.
    press(view, "#panel-tabs-work")
    assert has_element?(view, "#{@shown} #wb-hold-#{allowed.ref}")
    press(view, "#panel-tabs-decisions")
    assert has_element?(view, "#{@shown} #{card}")
    press(view, "#panel-tabs-logs")
    press(view, "#panel-tabs-decisions")
    refute has_element?(view, "#thread-inspector")
    assert has_element?(view, "#{@open}:not([inert]) #{@shown} #{card}")

    # A second tap leads to the list, and one answered there keeps its place.
    press(view, "#panel-tabs-decisions")
    refute has_element?(view, @shown)
    press(view, "#workbench-row-#{waits.id}")
    press(view, "#wb-decision-ask-#{waits.ref}-opt-0")
    press(view, "#workbench-back")
    assert has_element?(view, "#decision-asks > li:nth-child(1)", "Answered")
  end

  @tag spec: "ontic.web.threads.req.panel_decisions"
  test "a thread with no decision says what will stand there", %{conn: conn} do
    view = thread!(conn)
    render_hook(view, "workbench_room", %{"room" => "one"})
    refute has_element?(view, "#panel-tabs-decisions [data-dot]")
    press(view, "#panel-tabs-decisions")
    render_async(view)
    assert has_element?(view, "#decisions-empty")
  end

  @tag spec: "ontic.web.threads.req.panel_tabs"
  test "on the phone it is one sheet: each tab brings the row along, and Close closes all of it",
       %{conn: conn, at: at} do
    decision!(at, "The bridge")
    view = thread!(conn)
    render_hook(view, "workbench_room", %{"room" => "phone"})
    refute has_element?(view, @open)
    press(view, "#workbench-toggle")
    assert has_element?(view, "#{@open} #workbench-panel-tabs-work[aria-checked=true]", "1")

    press(view, "#workbench-panel-tabs-logs")
    render_async(view)
    assert has_element?(view, "#thread-inspector #logs-panel-tabs-logs[aria-checked=true]")
    assert has_element?(view, "#logs-panel-tabs-work", "1")
    assert has_element?(view, "#logs-panel-tabs-decisions [data-dot]")
    assert has_element?(view, @under)

    # Another tab leads back to what waits under it.
    press(view, "#logs-panel-tabs-decisions")
    refute has_element?(view, "#thread-inspector")
    assert has_element?(view, "#{@open} #workbench-panel-tabs-decisions[aria-checked=true]")

    press(view, "#workbench-panel-tabs-logs")
    render_async(view)
    press(view, "#inspector-close")
    refute has_element?(view, "#thread-inspector")
    refute has_element?(view, @open)
  end

  @tag spec: "ontic.web.threads.req.workbench_place"
  test "with room for both they stand beside each other", %{conn: conn, at: at} do
    decision!(at, "The bridge")
    view = thread!(conn)
    render_hook(view, "workbench_room", %{"room" => "both"})
    render_click(view, "toggle_inspector")
    press(view, "#workbench-toggle")
    assert has_element?(view, "#thread-inspector")
    assert has_element?(view, "#{@open}:not([inert])")
    assert has_element?(view, "#thread[data-workbench-open][data-inspector-open]")
    # Logs has its own card there, so the workbench's offers it no second time.
    refute has_element?(view, "#panel-tabs-logs")

    # A narrower window leaves the Inspector there.
    render_hook(view, "workbench_room", %{"room" => "one"})
    assert has_element?(view, "#thread-inspector")
    assert has_element?(view, @under)
  end

  @tag spec: "ontic.web.threads.req.two_cards"
  test "the button for two cards says whether both stand, and one card is the workbench",
       %{conn: conn, at: at} do
    decision!(at, "The bridge")
    view = thread!(conn)
    render_hook(view, "workbench_room", %{"room" => "one"})
    assert has_element?(view, "#workbench-cards[aria-pressed=false][title='Two cards']")
    press(view, "#panel-tabs-logs")
    render_async(view)
    assert has_element?(view, "#thread-inspector #logs-cards")
    assert has_element?(view, @under)

    # The browser made the room.
    render_hook(view, "workbench_room", %{"room" => "both"})
    assert has_element?(view, "#{@open}:not([data-under])")
    assert has_element?(view, "#workbench-cards[aria-pressed=true][title='One card']")

    render_hook(view, "one_card", %{})
    refute has_element?(view, "#thread-inspector")
    assert has_element?(view, "#{@open}:not([data-under])")
    assert has_element?(view, "#workbench-cards[aria-pressed=false]")
  end

  @tag spec: "ontic.web.threads.req.workbench_place"
  test "every thread has it open in its place from the first paint, and Home has none",
       %{conn: conn} do
    for {path, place?} <- [{~p"/chat/triage-pm", true}, {~p"/", false}] do
      page = conn |> get(path) |> html_response(200) |> LazyHTML.from_document()
      assert page |> LazyHTML.query("#thread[data-workbench]") |> Enum.any?() == place?
      assert page |> LazyHTML.query(@open <> "[data-itself]") |> Enum.any?() == place?
    end

    # The browser says with the socket how much room there is.
    for {room, open?} <- [{"both", true}, {"one", true}, {"over", false}] do
      {:ok, view, _html} =
        conn |> put_connect_params(%{"workbench_room" => room}) |> live(~p"/chat/triage-pm")

      assert has_element?(view, @open) == open?
    end
  end

  @stands @open <> "[data-stands]"

  @tag spec: "ontic.web.threads.req.workbench_place"
  test "beside the text it is open on every thread, and nothing closes it",
       %{conn: conn, at: at} do
    view = thread!(conn)
    refute has_element?(view, @open)

    # It opens by itself, on the info of the thread, and says that nobody asked for the keys.
    render_hook(view, "workbench_room", %{"room" => "one"})
    assert has_element?(view, "#{@stands}[data-itself]:not([inert]) #workbench-list")
    refute has_element?(view, "#workbench-close")
    render_hook(view, "close_workbench", %{})
    assert has_element?(view, @stands)

    # The header's button leads to what waits, and never closes it.
    hold = decision!(at, "The bridge")
    press(view, "#workbench-toggle")

    assert has_element?(
             view,
             "#{@stands}:not([data-itself]) #{@shown} #wb-decision-ask-#{hold.ref}"
           )

    # The next thread has it at once.
    {:ok, next} = Ontic.Threads.create_standalone(%{}, by: :owner)
    render_patch(view, "/chat/" <> next.id)
    assert has_element?(view, "#{@stands}[data-itself]")
    refute has_element?(view, "#wb-decision-ask-#{hold.ref}")
  end

  @tag spec: "ontic.web.threads.req.workbench_place"
  test "a narrower window closes it, but not over an open item", %{conn: conn, at: at} do
    hold = decision!(at, "The bridge")
    decision!(at, "The road")
    view = thread!(conn)
    render_hook(view, "workbench_room", %{"room" => "one"})
    render_hook(view, "workbench_room", %{"room" => "over", "item" => false})
    refute has_element?(view, @open)

    render_hook(view, "workbench_room", %{"room" => "one"})
    open_item(view, "#decision-ask-#{hold.ref}")
    render_hook(view, "workbench_room", %{"room" => "over", "item" => true})
    assert has_element?(view, "#{@open} #{@shown} #wb-decision-ask-#{hold.ref}")
    # There it has its Close again.
    press(view, "#workbench-close")
    refute has_element?(view, @open)
  end

  @tag spec: "ontic.web.threads.req.workbench_place"
  test "it opens under an Inspector that is there, which stays", %{conn: conn} do
    view = thread!(conn)
    render_click(view, "toggle_inspector")
    render_hook(view, "workbench_room", %{"room" => "one"})
    assert has_element?(view, "#thread-inspector")
    assert has_element?(view, @under)
    press(view, "#inspector-close")
    assert has_element?(view, "#{@stands}:not([inert])")
  end

  test "a link opens its list", %{conn: conn, at: at} do
    decision!(at, "The bridge")
    decision!(at, "The road")
    view = thread!(conn, ~p"/chat/triage-pm?workbench=all")
    wait_for(view, "#{@open} #workbench-rows > li:nth-child(2)")

    # The address no longer opens it once they closed it.
    render_hook(view, "close_workbench", %{})
    render_click(view, "toggle_inspector")
    press(view, "#inspector-close")
    refute has_element?(view, @open)
  end

  test "a link to what waits opens it", %{conn: conn, at: at} do
    decision!(at, "Another")
    hold = decision!(at, "The bridge")
    view = thread!(conn, ~p"/chat/triage-pm?item=#{hold.ref}")
    wait_for(view, "#{@open} #{@shown} #wb-decision-ask-#{hold.ref}-opt-0")
  end

  test "an answer from elsewhere shows in the open card", %{conn: conn, at: at} do
    hold = tool!(at, "rm -rf /a")
    view = thread!(conn)
    card = open_item(view, "#hold-#{hold.ref}")
    {:ok, denied} = Holds.deny(:owner, hold.id, nil)
    OnticWeb.ThreadLive.Thread.tell_hold({:chat, at.agent.id}, denied)
    wait_for(view, "#{@shown} #{card}-receipt", "Denied at")
    assert has_element?(view, "#hold-" <> hold.ref, "Denied")
  end

  @tag spec: "ontic.web.threads.req.workbench_rail"
  test "full screen starts on what waits longest, with the list still there", %{
    conn: conn,
    at: at
  } do
    view = thread!(conn)
    press(view, "#workbench-toggle")
    press(view, "#workbench-full")
    # With nothing to open it stays on the list.
    refute has_element?(view, "#workbench-body[data-at]")
    refute has_element?(view, "#workbench-rail-toggle")

    [one, two] = for topic <- ~w(One Two), do: decision!(at, topic)
    view = thread!(conn)
    wait_for(view, "#decision-ask-#{two.ref}")
    press(view, "#workbench-toggle")
    refute has_element?(view, "#workbench-body[data-at]")
    press(view, "#workbench-full")
    assert has_element?(view, "#{@shown} #wb-decision-ask-#{one.ref}-opt-0")
    refute has_element?(view, "#{@shown} [aria-checked=true], #{@shown} input:checked")

    assert has_element?(view, "#workbench-list:not([hidden]) #workbench-needs", "2")
    assert has_element?(view, "#workbench-row-#{one.id}[aria-current=true]")
    press(view, "#workbench-row-#{two.id}")
    assert has_element?(view, "#{@shown} #wb-decision-ask-#{two.ref}")
    assert has_element?(view, "#workbench-row-#{two.id}[aria-current=true]")

    # What was answered unfolds in the rail too, with an item open.
    press(view, "#wb-decision-ask-#{two.ref}-opt-0")
    wait_for(view, "#workbench-reset")
    press(view, "#workbench-reset")
    press(view, "#workbench-earlier")
    assert has_element?(view, "#workbench-earlier-rows [aria-current=true]", "Two")

    press(view, "#workbench-full")
    assert has_element?(view, "#workbench-list[hidden]")
    refute has_element?(view, "#workbench-row-#{two.id}")
  end

  @tag spec: "ontic.web.threads.req.workbench_full"
  test "it grows to full screen in its place and comes back on the same item", %{
    conn: conn,
    at: at
  } do
    hold = decision!(at, "The bridge")
    decision!(at, "The harbor")
    view = thread!(conn)
    card = open_item(view, "#decision-ask-#{hold.ref}")
    full = "#thread-workbench[data-fullscreen=true]"
    refute has_element?(view, full)

    press(view, "#workbench-full")
    assert has_element?(view, "#{full} #{@shown} #{card}-opt-1", "Ship now")
    assert has_element?(view, "#workbench-title", "Triage PM · Workbench")
    # Escape presses the one that is marked: first out of full screen, then to the list.
    assert has_element?(view, "#workbench-full[data-escape][aria-pressed=true]")
    refute has_element?(view, "#workbench-back[data-escape]")

    press(view, "#workbench-turn")
    id = "decision-ask-#{hold.ref}"
    assert_push_event(view, "ask:reveal", %{id: ^id})
    refute has_element?(view, full)
    assert has_element?(view, "#{@open} #{@shown} #{card}-opt-1")

    press(view, "#workbench-full")
    render_hook(view, "close_workbench", %{})
    open_item(view, "#decision-ask-#{hold.ref}")
    refute has_element?(view, full)
  end

  test "a linked thread keeps the row of what was answered on its machine", %{conn: conn} do
    slug = "0193a0a0-0000-7000-8000-0000000000c3"
    FleetStub.use_stub!(thread_backoff: [5_000])

    items =
      for {n, topic} <- [{31, "Old backups"}, {32, "The bridge"}] do
        detail = %{
          "hold" => %{
            "ref" => "h-#{n}",
            "kind" => "decision_ask",
            "payload" => %{"topic" => topic, "question" => "Now?", "options" => ["Yes", "No"]}
          }
        }

        %{
          "id" => "decision-h-#{n}",
          "kind" => "decision_ask",
          "group" => "decide",
          "title" => "Waits",
          "who" => "Chat",
          "session_id" => "an-ended-session",
          "thread" => slug,
          "detail" => detail,
          "digest" => Remote.digest(detail)
        }
      end

    agent = %{"slug" => slug, "name" => "Restore test", "presence" => "idle", "open" => true}
    snapshot = Map.merge(FleetStub.snapshot(), %{"waiting" => items, "agents" => [agent]})
    FleetStub.online!("annex", snapshot, &Plug.Conn.send_resp(&1, 503, ""))

    {:ok, view, _html} = live(conn, "/instances/annex/chat/" <> slug)
    marker = "#object-peer-annex--decision-ask-h-31"
    assert has_element?(view, "#remote-holds #{marker}[data-status=pending]", "Old backups")
    assert has_element?(view, "#thread[data-workbench]")
    assert has_element?(view, "#workbench-toggle", "2")
    card = open_item(view, marker)
    assert has_element?(view, "#{@open} #{@shown} #{card}-opt-0", "Yes")
    press(view, "#workbench-full")

    assert has_element?(
             view,
             "[data-fullscreen=true] #workbench-title",
             "Restore test · Workbench"
           )

    press(view, "#workbench-full")

    # The Inspector takes its place there too, and its tab brings it back.
    render_hook(view, "inspect_tab", %{"tab" => "usage", "profile" => "none"})
    assert has_element?(view, "#thread-inspector")
    assert has_element?(view, "#{@under} #{@shown} #{card}-opt-0")
    press(view, "#panel-tabs-work")
    refute has_element?(view, "#thread-inspector")
    assert has_element?(view, "#{@open}:not([inert]) #{@shown} #{card}-opt-0")

    Store.update("annex", &put_in(&1.snapshot["waiting"], tl(items)))
    :ok = Ontic.Attention.broadcast()
    wait_for(view, "#{@shown} #item-missing", "answered already")
    press(view, "#workbench-back")
    assert has_element?(view, "#workbench-rows > li:nth-child(1)", "Settled")
    assert has_element?(view, "#workbench-rows > li:nth-child(2)", "Your call")
  end
end
