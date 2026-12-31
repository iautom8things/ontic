defmodule OnticWeb.BwQuickDrawerTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 1]

  alias Ontic.Bw.Store
  alias Ontic.Projects

  setup :register_and_log_in_owner

  setup do
    u = System.unique_integer([:positive])
    root = "/bwui-drawer/#{u}"
    core = root <> "/core"

    :ok =
      Store.put_for_test(%{path: core, domain: :work}, [
        ticket("cr-1a", %{"title" => "Ship the board tab"}),
        ticket("cr-2a", %{"title" => "Wire the drawer", "status" => "in_progress"})
      ])

    :ok =
      Store.put_for_test(%{path: root <> "/api", domain: :work}, [
        ticket("api-1a", %{"labels" => ["backend"]})
      ])

    {:ok, project} =
      Projects.create(:owner, %{
        name: "Core #{u}",
        slug: "core-#{u}",
        domain: :work,
        workdir: core
      })

    %{project: project, core: core}
  end

  @tag spec: ["ontic.web.shell.req.filter_bar", "ontic.web.shell.req.bw_quick_drawer"]
  test "board and label filters stay visible and clearable when returning to one board, including unlinked projects",
       %{conn: conn, project: project} do
    {:ok, view, _html} = live(conn, ~p"/projects/#{project.slug}")
    render_async(view)
    render_hook(view, "open_bw_drawer", %{"refs" => ["cr-2a", "api-1a"]})
    view |> element("#bwq-scope-all") |> render_click()

    view
    |> form("#bwq-filters", %{"bww" => %{"board" => "api", "label" => "backend"}})
    |> render_change()

    view |> element("#bwq-scope-project") |> render_click()

    assert has_element?(view, "#bwq-filters-board-chip[data-set]", "Board: api")
    assert has_element?(view, "#bwq-filters-board-clear")
    assert has_element?(view, "#bwq-filters-label-chip[data-set]", "Label: backend")
    assert has_element?(view, "#bwq-filters-label-clear")
    assert has_element?(view, "#bwq-filters-count", "2")
    assert has_element?(view, "#bwq-row-api-api-1a")
    refute has_element?(view, "#bwq-row-core-cr-2a")

    view |> form("#bwq-filters", %{"bww" => %{"q" => "no such ticket"}}) |> render_change()
    assert has_element?(view, "#bwq-empty", "No tickets match these filters.")

    view |> element("#bwq-filters-clear-phone") |> render_click()
    refute has_element?(view, "#bwq-filters-count")
    assert has_element?(view, "#bwq-row-api-api-1a")
    assert has_element?(view, "#bwq-row-core-cr-2a")
  end

  @tag spec: "ontic.web.shell.req.bw_quick_drawer"
  test "closed is empty, Cmd+B opens scoped on-screen tickets, filters, opens details, and closes on Escape",
       %{conn: conn, project: project} do
    assert render_component(OnticWeb.BwQuickDrawer, id: "bw-quick") ==
             ~s(<div id="bw-quick"></div>)

    assert OnticWeb.BwQuickDrawer.project_for(%{project: project}) == project
    assert OnticWeb.BwQuickDrawer.project_for(%{thread: %{project: project}}) == project

    assert OnticWeb.BwQuickDrawer.project_for(%{agent: %{project_id: project.id}}).id ==
             project.id

    assert OnticWeb.BwQuickDrawer.project_for(%{}) == nil

    {:ok, view, _html} = live(conn, ~p"/projects/#{project.slug}")
    render_async(view)
    assert has_element?(view, "#shell-keys #bw-quick")
    refute has_element?(view, "#bw-quick-drawer")

    render_hook(view, "open_bw_drawer", %{"refs" => ["cr-2a", "zz-99", "api-1a"]})

    assert has_element?(view, "#bw-quick-drawer[data-keys-dialog]")
    assert has_element?(view, "#bwq-scope-project[aria-checked=true]", project.name)
    assert has_element?(view, "#bwq-view-on_screen[aria-current=true]")
    assert has_element?(view, "#bwq-row-core-cr-2a")
    assert has_element?(view, "#bwq-row-api-api-1a")

    view |> element("#bwq-view-in_progress") |> render_click()
    assert has_element?(view, "#bwq-row-core-cr-2a")
    refute has_element?(view, "#bwq-row-core-cr-1a")

    view |> element("#bwq-view-all") |> render_click()
    refute has_element?(view, "#bwq-row-api-api-1a")
    view |> element("#bwq-scope-all") |> render_click()
    assert has_element?(view, "#bwq-scope-all[aria-checked=true]")

    view |> form("#bwq-filters", %{"bww" => %{"board" => "api"}}) |> render_change()
    assert has_element?(view, "#bwq-filters-board-chip[data-set]", "api")
    refute has_element?(view, "#bwq-row-core-cr-1a")
    view |> element("#bwq-filters-clear") |> render_click()

    view |> element("#bwq-row-core-cr-1a") |> render_click()
    assert has_element?(view, "#bwq-detail", "Ship the board tab")
    refute has_element?(view, "#bwq-rows")
    # The browser keeps a sheet with data-back open when it closes.
    assert has_element?(view, "#bw-quick-drawer[data-back]")

    view |> with_target("#bw-quick") |> render_hook("bwq-escape", %{})
    refute has_element?(view, "#bwq-detail")
    assert has_element?(view, "#bwq-rows")
    refute has_element?(view, "#bw-quick-drawer[data-back]")

    view |> with_target("#bw-quick") |> render_hook("bwq-escape", %{})
    refute has_element?(view, "#bw-quick-drawer")
  end

  @tag spec: "ontic.web.shell.req.bw_quick_drawer"
  test "the open drawer follows ticket changes, and closing it drops the shell's subscription",
       %{conn: conn, core: core} do
    {:ok, view, _html} = live(conn, ~p"/projects")
    refute "bw:tickets" in Registry.keys(Ontic.PubSub, view.pid)

    render_hook(view, "open_bw_drawer", %{"refs" => []})
    assert "bw:tickets" in Registry.keys(Ontic.PubSub, view.pid)
    view |> element("#bwq-view-all") |> render_click()

    :ok =
      Store.put_for_test(%{path: core, domain: :work}, [
        ticket("cr-1a"),
        ticket("cr-2a", %{"status" => "in_progress"}),
        ticket("cr-9a", %{"title" => "Arrived while open"})
      ])

    eventually(fn -> has_element?(view, "#bwq-row-core-cr-9a") end)

    view |> with_target("#bw-quick") |> render_hook("bwq-close", %{})
    refute has_element?(view, "#bw-quick-drawer")
    refute "bw:tickets" in Registry.keys(Ontic.PubSub, view.pid)
  end

  defp ticket(id, attrs \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "title" => "Ticket " <> id,
        "status" => "open",
        "updated_at" => DateTime.to_iso8601(DateTime.utc_now())
      },
      attrs
    )
  end
end
