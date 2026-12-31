defmodule OnticWeb.LinkedProjectsTest do
  # A project of a linked machine in the sidebar, on Projects and in New thread.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform

  import Ontic.RuntimeCase, only: [eventually: 1]
  import Phoenix.LiveViewTest

  alias Ontic.Fleet.Pins
  alias Ontic.{FleetStub, Projects, ToolsHelpers}

  @slug "0193a0a0-0000-7000-8000-000000000009"
  @row "#peer-project-annex--larch"

  setup :register_and_log_in_owner

  setup do
    ToolsHelpers.clean_secrets(%{})
    FleetStub.use_stub!()
    :ok
  end

  defp larch(more \\ %{}) do
    lead = %{"slug" => "larch-pm", "name" => "Larch lead"}

    Map.merge(
      %{"slug" => "larch", "name" => "The larch", "domain" => "work", "lead" => lead},
      more
    )
  end

  # What annex answers to a new thread, and each one asked for goes to the test.
  defp online!(leads, answer \\ {200, %{"slug" => @slug}}) do
    test = self()
    listed = [%{"slug" => "larch", "domain" => "work"}]

    snapshot =
      Map.merge(FleetStub.snapshot(), %{
        "waiting" => [],
        "workers" => [],
        "agents" => [],
        "projects" => listed,
        "leads" => leads
      })

    FleetStub.online!("annex", snapshot, fn
      %{method: "POST", request_path: "/peer/v1/operator/threads"} = conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:asked, Jason.decode!(body)})
        {status, json} = answer
        conn |> Plug.Conn.put_status(status) |> Req.Test.json(json)

      conn ->
        Plug.Conn.send_resp(conn, 404, "")
    end)
  end

  defp open(view, row) do
    view
    |> with_target("#rail")
    |> render_hook("ctx_open", %{"row" => row, "x" => 10, "y" => 10})

    view
  end

  @tag spec: ["ontic.web.shell.req.federated_views", "ontic.web.project.req.index"]
  test "it goes by its name, and Projects says its domain and PM and filters it", c do
    online!([larch()])
    {:ok, view, _html} = live(c.conn, "/projects")
    assert has_element?(view, @row, "The larch")
    assert has_element?(view, "#peer-project-row-annex--larch", "The larch")
    assert has_element?(view, "#peer-project-row-annex--larch", "Work project. PM: Larch lead.")

    filter = &(view |> element("#projects-filter") |> render_change(%{"q" => &1}))
    filter.("larch")
    assert has_element?(view, "#peer-project-row-annex--larch")
    refute has_element?(view, "#projects-no-match")
    filter.("no such thing")
    refute has_element?(view, "#peer-project-row-annex--larch")
    assert has_element?(view, @row)
    view |> element("#clear-filters") |> render_click()
    render_click(view, "filter-domain", %{"domain" => "personal"})
    refute has_element?(view, "#peer-project-row-annex--larch")
  end

  @tag spec: "ontic.web.shell.req.federated_views"
  test "with an older Ontic there it goes by its slug", c do
    online!(nil)
    {:ok, view, _html} = live(c.conn, "/projects")
    assert has_element?(view, @row, "larch")
    refute has_element?(view, "#peer-project-row-annex--larch", "PM:")
  end

  @tag spec: ["ontic.web.shell.req.row_menus", "ontic.web.threads.req.new_thread"]
  test "its row has a menu, whose New thread opens one there at once", c do
    online!([larch()])
    {:ok, view, _html} = live(c.conn, "/projects")
    open(view, "peer-project-annex--larch")
    assert has_element?(view, "#rail-ctx-copy-slug[data-copy-menu='larch']")
    board = "/instances/annex/projects/larch?tab=tickets"
    assert has_element?(view, "#rail-ctx-project-tickets[href='#{board}']")
    edit = "/instances/annex/projects/larch?edit=true"
    assert has_element?(view, "#rail-ctx-project-edit[href='#{edit}']")

    for id <- ~w(worktrees backfill),
        do: refute(has_element?(view, "#rail-ctx-project-#{id}"))

    view |> element("#rail-ctx-project-new", "New thread in The larch") |> render_click()
    assert_receive {:asked, %{"project" => "larch", "domains" => "work"}}, 5_000
    assert_redirect(view, "/instances/annex/chat/" <> @slug, 5_000)
  end

  @tag spec: "ontic.web.project.req.linked_pin"
  test "the owner unpins it from the sidebar and pins it again on its page", c do
    online!([larch()])
    {:ok, view, _html} = live(c.conn, "/projects")
    open(view, "peer-project-annex--larch")
    view |> element("#rail-ctx-project-unpin") |> render_click()
    assert eventually(fn -> not has_element?(view, @row) end)
    assert render(view) =~ "Unpinned The larch from the sidebar."
    assert has_element?(view, "#peer-project-row-annex--larch")

    # A page opened later has the same sidebar.
    {:ok, page, _html} = live(c.conn, "/instances/annex/projects/larch")
    render_async(page)
    refute has_element?(page, @row)
  end

  @tag spec: ["ontic.web.project.req.linked_pin", "ontic.web.project.req.index"]
  test "Projects lists all of them, and the sidebar those that are pinned there", c do
    quiet = fn slug, pinned? ->
      larch(%{"slug" => slug, "name" => "The " <> slug, "rail_pinned" => pinned?})
    end

    # Nothing there names these two, so only the list of leads has them.
    online!([larch(%{"rail_pinned" => false}), quiet.("rowan", true), quiet.("elder", false)])
    {:ok, view, _html} = live(c.conn, "/projects")

    for slug <- ~w(larch rowan elder),
        do: assert(has_element?(view, "#peer-project-row-annex--" <> slug, "The " <> slug))

    assert has_element?(view, "#peer-project-annex--rowan")
    refute has_element?(view, "#peer-project-annex--elder")
    refute has_element?(view, @row)

    # The owner can pin one here that is not pinned there.
    :ok = Pins.pin({"annex", "elder"}, true)
    assert eventually(fn -> has_element?(view, "#peer-project-annex--elder") end)
  end

  @tag spec: "ontic.web.project.req.linked_pin"
  test "of an older Ontic it lists only what something there names, in the sidebar too", c do
    online!([larch(), larch(%{"slug" => "rowan", "name" => "The rowan"})])
    {:ok, view, _html} = live(c.conn, "/projects")
    assert has_element?(view, @row)
    assert has_element?(view, "#peer-project-row-annex--larch")
    refute has_element?(view, "#peer-project-row-annex--rowan")
  end

  @tag spec: "ontic.web.threads.req.new_thread"
  test "a refusal there stands in the sheet", c do
    online!([larch()], {422, %{"error" => "The larch has no PM yet."}})
    {:ok, view, _html} = live(c.conn, "/projects")
    open(view, "peer-project-annex--larch")
    view |> element("#rail-ctx-project-new") |> render_click()
    assert_receive {:asked, _body}, 5_000
    render_async(view)
    assert has_element?(view, "#shell-new-thread-sheet", "The larch has no PM yet.")
    refute has_element?(view, "#new-thread-local")
  end

  @tag spec: "ontic.web.shell.req.row_menus"
  test "one that the owner opened for the link starts nothing and has no board", c do
    online!([larch(%{"domain" => "personal", "shared" => true})])
    {:ok, view, _html} = live(c.conn, "/projects")
    open(view, "peer-project-annex--larch")
    assert has_element?(view, "#rail-ctx-copy-slug")
    refute has_element?(view, "#rail-ctx-project-new")
    refute has_element?(view, "#rail-ctx-project-tickets")
    refute has_element?(view, "#rail-ctx-project-edit")
  end

  @tag spec: "ontic.web.threads.req.new_thread"
  test "New thread in a project of both machines offers each of them", c do
    {:ok, cedar} = Projects.create(:owner, %{name: "Cedar", domain: :work})
    {:ok, alone} = Projects.create(:owner, %{name: "Alder", domain: :work})
    {:ok, _} = Projects.Lead.ensure(:owner, cedar)
    {:ok, _} = Projects.Lead.ensure(:owner, alone)
    there = larch(%{"slug" => cedar.slug, "name" => "Cedar", "no_repo" => true})
    online!([there])

    {:ok, view, _html} = live(c.conn, "/projects")
    open(view, "nav-projects-" <> cedar.slug)
    view |> element("#rail-ctx-project-new") |> render_click()
    assert has_element?(view, "#shell-new-thread-sheet", "New thread in Cedar")
    assert has_element?(view, "#new-thread-local")
    refute has_element?(view, "#new-thread-import-cli")
    view |> element("#new-thread-peer-annex") |> render_click()
    slug = cedar.slug
    assert_receive {:asked, %{"project" => ^slug}}, 5_000
    assert_redirect(view, "/instances/annex/chat/" <> @slug, 5_000)

    # One that this machine alone has opens here, with nothing to pick.
    {:ok, view, _html} = live(c.conn, "/projects")
    open(view, "nav-projects-" <> alone.slug)
    view |> element("#rail-ctx-project-new") |> render_click()
    {"/chat/" <> id, _flash} = assert_redirect(view, 5_000)
    assert Ontic.Threads.get(id).project_id == alone.id
  end
end
