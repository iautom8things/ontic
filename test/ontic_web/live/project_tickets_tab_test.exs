defmodule OnticWeb.ProjectTicketsTabTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.Projects
  alias Ontic.Bw.Store
  alias Ontic.Projects.BoardLinks

  defmodule ShowBw do
    @behaviour Ontic.Bw
    @impl Ontic.Bw
    def run([_c, _board, "show", id, "--json"]) do
      {:ok,
       Jason.encode!(%{
         "id" => id,
         "title" => "Old closed work",
         "status" => "closed",
         "description" => "Closed because the tab shipped.",
         "comments" => [%{"author" => "Owner", "text" => "Done here."}]
       })}
    end

    def run(_args), do: {:ok, "[]"}
    @impl Ontic.Bw
    def url(_path, _id), do: :bare
  end

  setup :register_and_log_in_owner

  setup do
    u = System.unique_integer([:positive])
    root = "/bwui-tab/#{u}"
    core = root <> "/core"

    :ok =
      Store.put_for_test(%{path: core, domain: :work}, [
        ticket("cr-1a", %{"title" => "Ship the board tab", "priority" => 1}),
        ticket("cr-2a", %{"title" => "Wire the drawer", "status" => "in_progress"}),
        ticket("cr-3a", %{"title" => "Fix the blocker", "blocked_by" => ["cr-1a"]}),
        ticket("cr-4a", %{
          "title" => "Old closed work",
          "status" => "closed",
          "updated_at" => "2026-01-01T00:00:00Z"
        })
      ])

    :ok = Store.put_for_test(%{path: root <> "/api", domain: :work}, [ticket("api-1a")])
    :ok = Store.put_for_test(%{path: root <> "/notes", domain: :personal}, [ticket("nt-1a")])

    {:ok, project} =
      Projects.create(:owner, %{
        name: "Core #{u}",
        slug: "core-#{u}",
        domain: :work,
        workdir: core
      })

    %{project: project, root: root}
  end

  @tag spec: "ontic.web.project.req.board_tab"
  test "Overview patches to the Board tab, which lists tickets by view, filters, and opens the detail panel",
       %{conn: conn, project: project} do
    {:ok, view, _html} = live(conn, ~p"/projects/#{project.slug}")
    render_async(view)
    assert has_element?(view, "#project-board-core[href='/tickets?board=core']")
    assert has_element?(view, "#project-board-summary-core", "1 in progress, 1 ready, 1 blocked")

    view |> element("#project-board-view-tickets") |> render_click()
    assert_patch(view, ~p"/projects/#{project.slug}?tab=tickets")
    render_async(view)
    assert has_element?(view, "#project-bw-workbench")

    assert has_element?(view, "#tab-tickets[aria-selected=true]", "Board")
    assert has_element?(view, "#bwt-board-core", "core")
    assert has_element?(view, "#bwt-counts-core", "1 in progress, 1 ready, 1 blocked")

    assert OnticWeb.ProjectLive.Tickets.counts_text(%{in_progress: 2, ready: 0, blocked: 1}) ==
             "2 in progress, 0 ready, 1 blocked"

    assert has_element?(view, "#ticket-view-recent[aria-current=true]")

    view |> element("#ticket-view-ready") |> render_click()
    assert has_element?(view, "#ticket-row-core-cr-1a")
    refute has_element?(view, "#ticket-row-core-cr-3a")

    view |> element("#ticket-view-blocked") |> render_click()
    assert has_element?(view, "#ticket-row-core-cr-3a")

    view |> element("#ticket-view-all") |> render_click()
    refute has_element?(view, "#ticket-row-core-cr-4a")

    view |> form("#ticket-filters", %{"bww" => %{"q" => "drawer"}}) |> render_change()
    assert has_element?(view, "#ticket-row-core-cr-2a")
    refute has_element?(view, "#ticket-row-core-cr-1a")
    view |> element("#ticket-filters-clear") |> render_click()
    assert has_element?(view, "#ticket-row-core-cr-1a")

    view |> element("#ticket-row-core-cr-3a") |> render_click()
    assert has_element?(view, "#ticket-panel #ticket-detail", "Blocked by")
    assert has_element?(view, "#ticket-start-worker[href*='ticket=cr-3a']")
    assert has_element?(view, "#ticket-full-ticket[href='/tickets/core/cr-3a']")

    # A blocker row opens that ticket in the same panel.
    view |> element("#ticket-related-core-cr-1a") |> render_click()
    assert has_element?(view, "#ticket-panel h2", "Ship the board tab")

    view |> element("#ticket-close-panel") |> render_click()
    refute has_element?(view, "#ticket-panel")
  end

  @tag spec: "ontic.web.project.req.board_tab"
  test "Link board takes a work board, names the rule for a personal one, and Unlink drops it",
       %{conn: conn, project: project} do
    {:ok, view, _html} = live(conn, ~p"/projects/#{project.slug}?tab=tickets")
    render_async(view)

    assert has_element?(view, "#bwt-link-api")
    refute has_element?(view, "#bwt-link-notes")
    assert has_element?(view, "#bwt-link", "Work projects only link work boards.")
    assert has_element?(view, "#bwt-link", "This list leaves out notes.")

    render_hook(view, "bwt-link-board", %{"board" => "notes"})
    assert has_element?(view, "#bwt-refused", "notes is a personal board.")
    refute Enum.any?(BoardLinks.for_project(project), &(&1.slug == "notes"))

    view |> element("#bwt-link-api") |> render_click()
    assert has_element?(view, "#bwt-board-api")
    assert has_element?(view, "#bwt-unlink-api")
    refute has_element?(view, "#bwt-unlink-core")

    view |> element("#bwt-unlink-api") |> render_click()
    refute has_element?(view, "#bwt-board-api")
  end

  @tag spec: "ontic.web.project.req.board_tab"
  test "closed ticket bodies survive refreshes and Add takes a catalog board onto the tab",
       %{conn: conn, project: project, root: root} do
    Ontic.TestEnv.put(Ontic.Bw, boards: [{root <> "/core", :work}], impl: ShowBw)
    {:ok, view, _html} = live(conn, ~p"/projects/#{project.slug}?tab=tickets")
    render_async(view)

    view
    |> with_target("#project-bw-workbench")
    |> render_click("bww-select", %{"board" => "core", "id" => "cr-4a"})

    render_async(view)
    assert has_element?(view, "#ticket-detail", "Closed because the tab shipped.")
    assert has_element?(view, "#ticket-detail [data-who=person]", "You")

    view |> form("#ticket-filters", %{"bww" => %{"q" => "closed"}}) |> render_change()
    assert has_element?(view, "#ticket-detail", "Closed because the tab shipped.")
    assert has_element?(view, "#ticket-detail", "Done here.")

    entry = catalog_board!()
    {:ok, added_project} = Ontic.Repos.ensure_project(:owner, entry.repo_key)
    {:ok, add_view, _html} = live(conn, ~p"/projects/#{added_project.slug}?tab=tickets")
    render_async(add_view)
    assert has_element?(add_view, "#bwt-add-0", "Add " <> entry.basename)
    add_view |> element("#bwt-add-0") |> render_click()
    refute has_element?(add_view, "#bwt-add-0")
    assert has_element?(add_view, "#bwt-board-" <> entry.basename)
  end

  defp catalog_board! do
    name = "bwui-add-#{System.unique_integer([:positive])}"
    path = Ontic.TestTmp.board!(Path.join(Ontic.TestTmp.dir!("bwui-add"), name))
    owner = self()
    on_exit(fn -> Ontic.Repos.Catalog.reset_owner!(owner) end)

    entry = %{
      repo_key: "octocat/" <> name,
      remote_owner: "octocat",
      basename: name,
      display_name: name,
      path: path,
      alternate_paths: [],
      domain: :personal,
      domain_source: :domain_rule,
      bw_listed?: false,
      has_bw_board?: true,
      last_activity_at: DateTime.utc_now()
    }

    :ok = Ontic.Repos.Catalog.put_for_test(entry)
    entry
  end

  defp ticket(id, attrs) do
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

  defp ticket(id), do: ticket(id, %{})
end
