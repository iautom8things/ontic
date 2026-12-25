defmodule OnticWeb.ThreadTuckAwayTest do
  # Inbox zero on the open thread: Settle or Snooze from its header or the
  # rail's menu lands on Home with a toast whose Undo restores the thread and
  # comes back to it; a settle of another thread, or from another tab, moves
  # nobody.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{Repo, Threads}
  alias Ontic.Threads.Thread

  setup :register_and_log_in_owner

  setup do
    owner = self()
    seeded = Ontic.ToolsHelpers.seed!()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    {:ok, thread} = Threads.create(seeded.triage, %{title: "Fix login"}, by: :owner)
    {:ok, other} = Threads.create(seeded.triage, %{title: "Billing export"}, by: :owner)
    %{thread: thread, other: other}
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

    view |> element("#thread-snooze-tomorrow") |> render_click()
    assert_patch(view, "/")
    assert Repo.get!(Thread, thread.id).snoozed_until
    assert has_element?(view, "#toast-info", "Snoozed “Fix login” until")
    view |> element("#toast-info-undo") |> render_click()
    assert_redirect(view, "/chat/" <> thread.id)
    refute Repo.get!(Thread, thread.id).snoozed_until

    # Settle in the header patches Home, shows Settled in other tabs, and Undo returns.
    reopened = page(conn, "/chat/" <> thread.id)
    reopened |> element("#thread-snooze-settle") |> render_click()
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
