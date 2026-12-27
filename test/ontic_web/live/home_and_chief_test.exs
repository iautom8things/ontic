defmodule OnticWeb.HomeAndChiefTest do
  # Home is a page with no thread, and the chief of staff's chat is one like any other
  # (ontic.decision.home_and_chief_of_staff).
  # async: false -- reads the shared rail and the usage fixture
  use OnticWeb.ConnCase, async: false

  @moduletag :web_pages

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{Agents, ToolsHelpers}
  alias OnticWeb.Live.Shell
  alias OnticWeb.ThreadLive.ContextMenu

  setup :register_and_log_in_owner
  setup do: %{s: ToolsHelpers.seed!()}

  defp page(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  @tag spec: ["ontic.web.threads.req.one_socket", "ontic.web.threads.req.home_placeholder"]
  test "one socket goes from Home to the chief, back and on to another chat", %{conn: conn} do
    view = page(conn, "/")
    pid = view.pid

    for gone <- ~w(#composer #entries>* #show-earlier #thread-mark #inspector-toggle),
        do: refute(has_element?(view, gone), gone)

    assert has_element?(view, "#thread-body[data-top=true] #home")
    assert has_element?(view, "#nav-home[aria-current=page]")

    view |> element("#home-ask-chief") |> render_click()
    assert_patch(view, "/chat/chief-of-staff")
    render_async(view)
    assert has_element?(view, "#thread-title", "Chief of staff")
    assert has_element?(view, "#composer[data-thread=chief-of-staff]")
    assert has_element?(view, "#thread-row-chief-of-staff[aria-current=page]")
    refute has_element?(view, "#nav-home[aria-current]")
    refute has_element?(view, "#home")
    refute has_element?(view, "#page-search")
    assert_push_event(view, "slash:catalog", %{hash: hash})

    render_patch(view, "/")
    render_async(view)
    assert has_element?(view, "#home")
    refute has_element?(view, "#composer")
    assert %{thread: nil, slug: nil, rejoining?: false} = assigns(view)

    # The field left with the last chat, so the next one needs the slash menu again.
    render_patch(view, "/chat/chief-of-staff")
    render_async(view)
    assert_push_event(view, "slash:catalog", %{hash: ^hash})

    render_patch(view, "/")
    render_patch(view, "/chat/triage-pm")
    render_async(view)
    assert has_element?(view, "#thread-title", "Triage PM")
    assert view.pid == pid
  end

  @tag spec: "ontic.web.threads.req.home_placeholder"
  test "Home still hears of workers and pull requests after a worker's thread", %{
    conn: conn,
    s: s
  } do
    ToolsHelpers.session!(s.worker, %{kind: :worker, ticket_ref: "bw-9k1", status: :running})
    view = page(conn, "/chat/bw-9k1")
    render_patch(view, "/")
    render_async(view)

    topics = Registry.keys(Ontic.PubSub, view.pid)
    for topic <- ["workers", Ontic.PrWatcher.topic()], do: assert(topic in topics, topic)
    refute Ontic.Workers.Server.topic() in topics
  end

  @tag spec: ["ontic.web.shell.req.phone_tabbar", "ontic.web.threads.req.phone_nav"]
  test "on the phone Home has the tab bar with nothing lit, and a chat has none", %{conn: conn} do
    home = page(conn, "/")
    assert has_element?(home, "#tabbar #tab-threads")
    refute has_element?(home, "#tabbar [aria-current=page]")
    refute has_element?(home, "#tabbar [data-state=current]")
    refute has_element?(page(conn, "/chat/chief-of-staff"), "#tabbar")
  end

  @tag spec: ["ontic.web.shell.req.context_menus", "ontic.web.shell.req.rail_menu"]
  test "a right click on Home opens a place's menu, and the chief's row has a chat's", %{
    conn: conn
  } do
    view = page(conn, "/")

    open = fn row ->
      view
      |> with_target("#rail")
      |> render_hook("ctx_open", %{"row" => row, "x" => 10, "y" => 10})
    end

    open.("nav-home")
    assert has_element?(view, "[role=menuitem]", "Open Home")
    refute has_element?(view, "#rail-ctx-settle")

    open.("thread-row-chief-of-staff")
    assert has_element?(view, "#rail-ctx-copy-link[data-copy-menu='/chat/chief-of-staff']")
    for id <- ~w(settle edit-agent group), do: assert(has_element?(view, "#rail-ctx-#{id}"), id)
  end

  @tag spec: "ontic.web.shell.req.active_state"
  test "Undo on Home brings an archived thread back and leaves Home lit", %{conn: conn, s: s} do
    {:ok, thread} = Ontic.Threads.create(s.triage, %{title: "Fix login"}, by: :owner)
    view = page(conn, "/chat/" <> thread.id)
    render_hook(view, "archive_thread", %{})
    render_patch(view, "/")
    render_hook(view, "unarchive_thread", %{"id" => thread.id})

    refute Ontic.Threads.get(thread.id).archived_at
    assert %{nav_active: :home, slug: nil} = assigns(view)
    assert has_element?(view, "#nav-home[aria-current=page]")
  end

  @tag spec: "ontic.web.threads.req.home_placeholder"
  test "a host without a chief offers no way to ask one", %{conn: conn} do
    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "No chief here", fn _change ->
        chief = from(a in Agents.Agent, where: a.slug == "chief-of-staff")
        {:ok, Ontic.Repo.update_all(chief, set: [slug: "someone-else"])}
      end)

    home = page(conn, "/")
    assert has_element?(home, "#thread-title", "Home")
    refute has_element?(home, "#home-ask-chief")
    refute has_element?(home, "#home-archived")
    refute has_element?(page(conn, "/look"), "#look-ask")
  end

  @tag spec: "ontic.web.threads.req.message_menu"
  test "Send to another agent offers the chief once, also while its chat is settled" do
    slugs = fn -> Enum.map(ContextMenu.targets("triage-pm"), & &1.slug) end
    assert hd(slugs.()) == "chief-of-staff"
    assert Enum.count(slugs.(), &(&1 == "chief-of-staff")) == 1

    {:ok, _} = Agents.settle(Agents.get("chief-of-staff"))

    refute Enum.any?(Shell.threads(), fn {_, rows} ->
             "chief-of-staff" in Enum.map(rows, & &1.slug)
           end)

    assert hd(slugs.()) == "chief-of-staff"
  end
end
