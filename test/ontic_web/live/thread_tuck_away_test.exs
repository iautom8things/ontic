defmodule OnticWeb.ThreadTuckAwayTest do
  # Inbox zero on the open thread: Settle or Snooze from its header or the
  # rail's menu lands on Home with a toast whose Undo restores the thread and
  # comes back to it; a settle of another thread, or from another tab, moves
  # nobody.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{Agents, Repo, Threads}
  alias Ontic.Threads.Thread

  setup :register_and_log_in_owner

  setup do
    owner = self()
    seeded = Ontic.ToolsHelpers.seed!()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    {:ok, thread} = Threads.create(seeded.triage, %{title: "Fix login"}, by: :owner)
    {:ok, other} = Threads.create(seeded.triage, %{title: "Billing export"}, by: :owner)
    %{thread: thread, other: other, pm: seeded.pm, worker: seeded.worker}
  end

  @tag spec: "ontic.web.threads.req.settle_inbox_zero"
  test "Settle and Snooze land on Home with Undo returning to the thread, while settling another thread stays put",
       %{conn: conn, thread: thread, other: other} do
    view = page(conn, "/chat/" <> thread.id)
    other_tab = page(conn, "/chat/" <> thread.id)

    # Settling another thread from the rail keeps the open thread in place.
    open_menu(view, "thread-row-" <> other.id)
    view |> element("#rail-ctx-settle") |> render_click()
    assert Repo.get!(Thread, other.id).settled_at
    assert has_element?(view, "#toast-info", "Settled “Billing export”.")
    refute has_element?(view, "#toast-info-undo[phx-value-to]")
    assert has_element?(view, "#thread-snooze-button")

    # Snooze refuses past times, then patches Home on Tomorrow and Undo returns.
    view |> form("#thread-snooze-form", %{until: "2020-01-01T09:00"}) |> render_submit()
    assert render(view) =~ "Pick a time still ahead to snooze this thread."

    from_more(view, "#thread-snooze-tomorrow")
    assert_patch(view, "/")
    assert Repo.get!(Thread, thread.id).snoozed_until
    assert has_element?(view, "#toast-info", "Snoozed “Fix login” until")
    view |> element("#toast-info-undo") |> render_click()
    assert_redirect(view, "/chat/" <> thread.id)
    refute Repo.get!(Thread, thread.id).snoozed_until

    # Settle in the header patches Home, shows Settled in other tabs, and Undo returns.
    reopened = page(conn, "/chat/" <> thread.id)
    from_more(reopened, "#thread-snooze-settle")
    assert_patch(reopened, "/")
    assert Repo.get!(Thread, thread.id).settled_at

    assert has_element?(
             reopened,
             "#toast-info-undo[phx-click=shell_unsettle][phx-value-id='#{thread.id}'][phx-value-to='/chat/#{thread.id}']"
           )

    assert eventually(fn -> has_element?(other_tab, "#thread-tucked", "Settled") end, 2_000)

    reopened |> element("#toast-info-undo") |> render_click()
    assert_redirect(reopened, "/chat/" <> thread.id)
    refute Repo.get!(Thread, thread.id).settled_at
  end

  @tag spec: "ontic.web.threads.req.thread_section"
  test "a right click in a thread settles, snoozes and archives it, with only what is valid now",
       %{conn: conn, thread: thread} do
    view = page(conn, "/chat/" <> thread.id)
    right_click(view)

    assert ids(view, "#page-ctx-menu [role=menuitem]") ==
             ~w(page-ctx-pin page-ctx-settle page-ctx-hour page-ctx-tomorrow page-ctx-monday page-ctx-custom
                page-ctx-archive page-ctx-annotate page-ctx-part)

    assert has_element?(view, "#page-ctx-archive + [role=separator] + #page-ctx-annotate")

    # More has the same acts right above Annotate page, and none at the old place.
    assert has_element?(view, "#thread-section + #thread-more-annotate")

    assert ids(view, "#thread-section button, #thread-section [role=menuitem]") ==
             ~w(thread-snooze-pin thread-snooze-settle thread-snooze-button thread-snooze-hour
                thread-snooze-tomorrow thread-snooze-monday thread-snooze-custom
                thread-snooze-archive)

    # Pin leaves the thread open, and Undo after an unpin keeps its first time.
    view |> element("#page-ctx-pin", "Pin to top") |> render_click()
    assert %{pinned_at: %DateTime{} = at} = Repo.get!(Thread, thread.id)
    right_click(view)
    view |> element("#page-ctx-unpin", "Unpin") |> render_click()
    refute Repo.get!(Thread, thread.id).pinned_at
    view |> element("#toast-info-undo") |> render_click()
    assert Repo.get!(Thread, thread.id).pinned_at == at

    right_click(view)
    view |> element("#page-ctx-settle") |> render_click()
    assert_patch(view, "/")
    assert Repo.get!(Thread, thread.id).settled_at

    view = page(conn, "/chat/" <> thread.id)
    right_click(view)
    refute has_element?(view, "#page-ctx-settle")
    view |> element("#page-ctx-unsettle", "Bring thread back") |> render_click()
    refute Repo.get!(Thread, thread.id).settled_at

    right_click(view)
    view |> element("#page-ctx-hour") |> render_click()
    assert_patch(view, "/")

    view = page(conn, "/chat/" <> thread.id)
    right_click(view)
    view |> element("#page-ctx-wake", "Wake thread now") |> render_click()
    refute Repo.get!(Thread, thread.id).snoozed_until

    right_click(view)
    view |> element("#page-ctx-archive") |> render_click()
    assert Repo.get!(Thread, thread.id).archived_at

    # An archived thread has none of them, and neither has the left rail's empty space.
    right_click(view)
    refute has_element?(view, "#page-ctx-menu [id^=page-ctx-settle]")
    refute has_element?(view, "#thread-section")
    from_more_page = page(conn, "/chat/" <> thread.id)
    right_click(from_more_page, false)

    assert ids(from_more_page, "#page-ctx-menu [role=menuitem]") ==
             ~w(page-ctx-annotate page-ctx-part)
  end

  @tag spec: "ontic.web.threads.req.thread_section"
  test "an agent's own chat settles and snoozes from inside as on the left rail, with no Archive",
       %{conn: conn, pm: pm} do
    # First the chief of staff's chat, as every test that changes both: an agent stays locked
    # until its test ends. It goes to Home like the others, and Home still links to it.
    chief = page(conn, "/chat/chief-of-staff")
    right_click(chief)
    chief |> element("#page-ctx-settle") |> render_click()
    assert_patch(chief, "/")
    assert Agents.get("chief-of-staff").settled_at
    assert has_element?(chief, "#toast-info-undo")
    assert eventually(fn -> not has_element?(chief, "#thread-row-chief-of-staff") end, 2_000)
    assert has_element?(chief, "#nav-home", "Home")
    assert has_element?(chief, "#home-ask-chief[href='/chat/chief-of-staff']")

    view = page(conn, "/chat/" <> pm.slug)
    other_tab = page(conn, "/chat/" <> pm.slug)
    right_click(view)
    assert has_element?(view, "#page-ctx-settle", "Settle thread")
    refute has_element?(view, "#page-ctx-archive")
    refute has_element?(view, "#thread-snooze-archive")

    from_more(view, "#thread-snooze-settle")
    assert_patch(view, "/")
    assert Agents.get(pm.slug).settled_at
    assert has_element?(view, "#toast-info", "Settled “#{pm.name}”.")
    assert eventually(fn -> has_element?(other_tab, "#thread-tucked", "Settled") end, 2_000)

    view |> element("#toast-info-undo") |> render_click()
    assert_redirect(view, "/chat/" <> pm.slug)
    refute Agents.get(pm.slug).settled_at
    assert eventually(fn -> not has_element?(other_tab, "#thread-tucked") end, 2_000)

    other_tab |> form("#thread-snooze-form", %{until: "2020-01-01T09:00"}) |> render_submit()
    assert render(other_tab) =~ "Pick a time still ahead to snooze this thread."
    right_click(other_tab)
    other_tab |> element("#page-ctx-monday") |> render_click()
    assert_patch(other_tab, "/")
    assert Agents.get(pm.slug).snoozed_until
    assert has_element?(other_tab, "#toast-info", "Snoozed “#{pm.name}” until")
  end

  @tag spec: "ontic.web.threads.req.thread_section"
  test "a worker's thread offers none of them", %{conn: conn, worker: worker} do
    Ontic.ToolsHelpers.session!(worker, %{
      kind: :worker,
      ticket_ref: "bw-tuck",
      status: :ended,
      end_reason: :finished,
      ended_at: DateTime.utc_now()
    })

    view = page(conn, "/chat/bw-tuck")
    right_click(view)
    assert ids(view, "#page-ctx-menu [role=menuitem]") == ~w(page-ctx-annotate page-ctx-part)
    refute has_element?(view, "#thread-section")
  end

  defp right_click(view, in_thread? \\ true),
    do:
      view
      |> element("#page-snap")
      |> render_hook("menu", %{"x" => 700, "y" => 300, "href" => nil, "thread" => in_thread?})

  defp ids(view, selector),
    do:
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query(selector)
      |> LazyHTML.attribute("id")

  # A row of More sends its event once More has closed (Surfaces.after_close/3).
  defp from_more(view, selector) do
    [ops] =
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query(selector)
      |> LazyHTML.attribute("phx-click")

    [detail] =
      for ["dispatch", %{"event" => "ontic:after-close", "detail" => detail}] <-
            Jason.decode!(ops),
          do: detail

    render_click(view, detail["event"], detail["value"])
  end

  defp open_menu(view, row),
    do:
      view
      |> with_target("#rail")
      |> render_hook("ctx_open", %{"row" => row, "x" => 120, "y" => 200})

  defp page(conn, path) do
    {:ok, view, _html} = live(conn, path)

    assert eventually(
             fn -> :sys.get_state(view.pid).socket.assigns[:loading_history] == nil end,
             2_000
           )

    view
  end
end
