defmodule OnticWeb.ThreadSideChatTest do
  # T3C on the thread page: /btw opens the side chat drawer beside a
  # project thread or a canonical chat, and the header's menu settles and
  # snoozes a thread.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{FakeHarness, Repo, Threads}
  alias Ontic.Runtime.SideChat
  alias Ontic.Threads.Thread

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    seeded = Ontic.ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    {:ok, thread} = Threads.create(seeded.triage, %{title: "Fix login"}, by: :owner)
    %{s: seeded, thread: thread}
  end

  @tag spec: "ontic.web.threads.req.side_chat"
  test "/btw opens the drawer, answers there and never reaches the thread",
       %{conn: conn, thread: thread} do
    view = page(conn, "/chat/" <> thread.id)
    refute has_element?(view, "#side-chat")
    refute Map.has_key?(:sys.get_state(view.pid).socket.assigns, :side_chat)

    say(view, "/btw !reply Four tests.", "m-btw-1")
    assert_push_event(view, "composer:sent", %{message_id: "m-btw-1"})
    assert has_element?(view, "#side-chat article", "!reply Four tests.")
    refute has_element?(view, "#entries [id*='m-btw-1']")
    assert :sys.get_state(view.pid).socket.assigns.session_id == nil

    assert eventually(
             fn -> has_element?(view, "#side-chat [data-status=done]", "Four tests.") end,
             5_000
           )

    view |> form("#side-chat-form", %{question: "!reply Still four."}) |> render_submit()
    assert_push_event(view, "side:asked", %{})

    assert has_element?(
             view,
             "#side-chat-form[phx-hook$=CompactComposer] #side-chat-input"
           )

    assert eventually(
             fn -> has_element?(view, "#side-chat [data-status=done]", "Still four.") end,
             5_000
           )

    # Another page on the thread opens the drawer again, as a reload would.
    again = page(conn, "/chat/" <> thread.id)
    assert has_element?(again, "#side-chat", "Still four.")

    view |> element("#side-chat-close") |> render_click()
    refute has_element?(view, "#side-chat")
    assert SideChat.whereis(thread.id) == nil
    assert eventually(fn -> not has_element?(again, "#side-chat") end, 2_000)
  end

  @tag spec: ["ontic.web.threads.req.side_chat", "ontic.runtime.session.req.side_chat"]
  test "/btw opens a side chat beside a PM's chat and Home's chief of staff, changing no agent",
       %{conn: conn, s: s} do
    agents = agent_rows()

    view = page(conn, "/chat/triage-pm")
    say(view, "/btw !reply Four tests.", "m-btw-pm")
    assert_push_event(view, "composer:sent", %{message_id: "m-btw-pm"})
    assert has_element?(view, "#side-chat article", "!reply Four tests.")
    refute has_element?(view, "#entries [id*='m-btw-pm']")

    assert eventually(
             fn -> has_element?(view, "#side-chat [data-status=done]", "Four tests.") end,
             5_000
           )

    assert SideChat.whereis(s.pm.id)

    # Home carries nothing for a side chat until one opens there.
    home = page(conn, "/")
    refute Map.has_key?(:sys.get_state(home.pid).socket.assigns, :side_chat)
    say(home, "/btw !reply Home too.", "m-btw-home")
    assert_push_event(home, "composer:sent", %{message_id: "m-btw-home"})

    assert eventually(
             fn -> has_element?(home, "#side-chat [data-status=done]", "Home too.") end,
             5_000
           )

    home |> element("#side-chat-close") |> render_click()
    refute has_element?(home, "#side-chat")
    assert SideChat.whereis(s.chief.id) == nil
    assert has_element?(view, "#side-chat")
    assert agent_rows() == agents
  end

  @tag spec: "ontic.web.threads.req.side_chat"
  test "/btw in a worker's or a helper's thread says where it works", %{conn: conn, s: s} do
    Ontic.ToolsHelpers.session!(s.worker, %{
      kind: :worker,
      project_id: s.triage.id,
      ticket_ref: "bw-btw",
      status: :ended,
      end_reason: :finished,
      ended_at: DateTime.utc_now()
    })

    parent = Ontic.ToolsHelpers.session!(s.pm, %{status: :ended})

    helper =
      Ontic.ToolsHelpers.session!(Ontic.Agents.get("helper"), %{
        kind: :helper,
        status: :ended,
        end_reason: :finished,
        parent_session_id: parent.id,
        turn: 0
      })

    for path <- ["/chat/bw-btw", "/chat/" <> helper.id] do
      view = page(conn, path)
      say(view, "/btw why?", "m-btw-2")

      assert has_element?(
               view,
               "#composer-error",
               "Side chats do not open on worker or helper threads. Remove /btw to send here, or ask in an agent chat or project thread."
             )

      refute has_element?(view, "#side-chat")
    end
  end

  defp agent_rows,
    do:
      Repo.all(
        from(a in Ontic.Agents.Agent,
          order_by: a.id,
          select: {a.id, a.name, a.version, a.updated_at}
        )
      )

  @tag spec: "ontic.web.threads.req.settle_snooze"
  test "the header menu settles, snoozes and wakes a project thread", %{
    conn: conn,
    thread: thread
  } do
    view = page(conn, "/chat/" <> thread.id)

    assert has_element?(
             view,
             "#thread-snooze-button[aria-label='Snooze or settle this thread']",
             "Snooze or settle"
           )

    refute has_element?(view, "#thread-tucked")

    # Settling the open thread lands on Home with Undo (req.settle_inbox_zero).
    view |> element("#thread-snooze-settle") |> render_click()
    assert_patch(view, "/")
    assert has_element?(view, "#toast-info", "Settled “#{thread.title}”.")
    assert Repo.get!(Thread, thread.id).settled_at

    view = page(conn, "/chat/" <> thread.id)
    assert has_element?(view, "#thread-tucked[data-lamp=done]", "Settled")
    assert has_element?(view, "#thread-snooze-unsettle", "Bring thread back")

    assert has_element?(
             view,
             "#thread-snooze-button[aria-label='Settled. Bring this thread back or snooze it']"
           )

    # The settled thread left its PM's row. A folded line draws no row,
    # the open thread's included; opened, it lists it as the current entry.
    assert has_element?(view, "#rail-older-toggle[aria-expanded=false]")
    refute has_element?(view, "#rail-older-rows")
    view |> element("#rail-older-toggle") |> render_click()
    assert has_element?(view, "#rail-older-rows #thread-row-#{thread.id}[aria-current=page]")
    assert [_one] = view |> render() |> LazyHTML.from_document() |> current_rail_rows()
    view |> element("#rail-older-toggle") |> render_click()

    view |> element("#thread-snooze-unsettle") |> render_click()
    refute has_element?(view, "#thread-tucked")

    view |> element("#thread-snooze-hour") |> render_click()
    assert_patch(view, "/")
    assert has_element?(view, "#toast-info", "Snoozed “#{thread.title}” until")

    view = page(conn, "/chat/" <> thread.id)
    assert has_element?(view, "#thread-tucked[data-lamp=quiet]", "Snoozed until")
    assert has_element?(view, "#thread-snooze-wake")
    view |> element("#thread-info") |> render_click()
    assert has_element?(view, "#session-info #thread-snooze-phone-button", "Snoozed until")
    view |> element("#thread-info") |> render_click()

    view |> element("#thread-snooze-wake") |> render_click()
    refute has_element?(view, "#thread-tucked")

    view |> form("#thread-snooze-form", %{until: "2020-01-01T09:00"}) |> render_submit()
    assert render(view) =~ "Pick a time still ahead to snooze this thread."
    assert Repo.get!(Thread, thread.id).snoozed_until == nil

    view |> element("#thread-info") |> render_click()
    assert has_element?(view, "#session-info #thread-snooze-phone-button", "Snooze or settle")

    canonical = page(conn, "/chat/triage-pm")
    refute has_element?(canonical, "#thread-snooze")
  end

  defp current_rail_rows(doc),
    do: doc |> LazyHTML.query("#rail [aria-current=page]") |> Enum.to_list()

  @tag spec: ["ontic.web.threads.req.side_chat", "ontic.web.shell.req.failure_states"]
  test "a side chat that could not start shows the failure with Diagnose", %{
    conn: conn,
    thread: thread
  } do
    # The harness is gone from this machine, so the side chat's start fails.
    %{shims: shims} = FakeHarness.setup()
    File.rm!(Path.join(shims, "claude"))

    view = page(conn, "/chat/" <> thread.id)
    say(view, "/btw why did the poller stop?", "m-btw-fail")

    assert eventually(fn -> has_element?(view, "#side-chat-error[data-failure]") end, 5_000)
    assert has_element?(view, "#side-chat-error-message[role=alert]", "could not start")
    assert has_element?(view, "#side-chat-error-diagnose", "Diagnose")
  end

  defp page(conn, path) do
    {:ok, view, _html} = live(conn, path)

    assert eventually(
             fn -> :sys.get_state(view.pid).socket.assigns[:loading_history] == nil end,
             2_000
           )

    view
  end

  defp say(view, text, mid),
    do:
      view |> element("#composer") |> render_hook("send", %{"text" => text, "message_id" => mid})
end
