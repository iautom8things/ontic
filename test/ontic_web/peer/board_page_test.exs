defmodule OnticWeb.Peer.BoardPageTest do
  # The Board and the Backfill of a project of this machine in a frame on a linked one: each tab
  # alone, with all that it can do.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.project.req.framed_board"

  import OnticWeb.FramedPage
  import Phoenix.LiveViewTest

  alias Ontic.{Instances, Ledger, Projects, Repo, Sources, TestTmp}
  alias Ontic.Backfill.Run
  alias Ontic.Bw.Store
  alias Ontic.Projects.BoardLinks

  setup do
    link!()

    u = System.unique_integer([:positive])
    root = "/framed-board/#{u}"

    :ok =
      Store.put_for_test(%{path: root <> "/garden", domain: :work}, [
        %{"id" => "gd-1a", "title" => "Plant the beans", "status" => "open"}
      ])

    :ok = Store.put_for_test(%{path: root <> "/shed", domain: :work}, [])

    {:ok, project} =
      Projects.create(:owner, %{
        name: "Garden",
        slug: "garden-#{u}",
        domain: :work,
        workdir: root <> "/garden"
      })

    %{project: project, shed: root <> "/shed"}
  end

  test "it has the boards and their tickets and nothing else of the project", %{project: project} do
    view = open("/projects/#{project.slug}/board")
    assert has_element?(view, "#bwt-board-garden", "garden")
    assert has_element?(view, "#bwt-sync-garden", "Sync")
    assert has_element?(view, "#bwt-create-garden[href='#{prefix()}/tickets/new?board=garden']")

    for left_out <- ["#project-tabs", "#boards-there", "#project-more", "#rail"],
        do: refute(has_element?(view, left_out))

    view |> element("#ticket-view-all") |> render_click()
    view |> element("#ticket-row-garden-gd-1a") |> render_click()
    assert has_element?(view, "#ticket-panel h2", "Plant the beans")
    assert has_element?(view, "#ticket-start-worker[href*='ticket=gd-1a']")
  end

  test "a board is linked and unlinked on this machine", %{project: project} do
    view = open("/projects/#{project.slug}/board")
    view |> element("#bwt-link-shed") |> render_click()
    assert has_element?(view, "#bwt-board-shed")
    assert "shed" in for(board <- BoardLinks.for_project(project), do: board.slug)

    view |> element("#bwt-unlink-shed") |> render_click()
    refute has_element?(view, "#bwt-board-shed")
    refute "shed" in for(board <- BoardLinks.for_project(project), do: board.slug)
  end

  test "a new ticket is there by itself", %{project: project} do
    view = open("/projects/#{project.slug}/board")
    assert has_element?(view, "#bwt-counts-garden", "1 ready")

    :ok =
      Store.put_for_test(%{path: project.workdir, domain: :work}, [
        %{"id" => "gd-1a", "title" => "Plant the beans", "status" => "in_progress"}
      ])

    send(view.pid, {:bw_tickets_changed, project.workdir, ["gd-1a"], "sha"})
    send(view.pid, :refresh)
    assert has_element?(view, "#bwt-counts-garden", "1 in progress")
  end

  test "a board linked elsewhere is there by itself", %{project: project, shed: shed} do
    view = open("/projects/#{project.slug}/board")
    {:ok, _link} = BoardLinks.link(project, shed, by: :owner)
    send(view.pid, {:ledger_changed, %{change_id: "c-1", tables: ["project_boards"]}})
    assert has_element?(view, "#bwt-board-shed")
  end

  test "a project that is not there gets one sentence and a way back" do
    view = open("/projects/no-such-garden/board")

    assert has_element?(
             view,
             "#project-tab-gone",
             "#{Instances.name()} has no project with the short name no-such-garden."
           )

    assert has_element?(view, "#project-tab-back[href='#{prefix()}/projects']")
    refute has_element?(view, "#project-tickets")
  end

  @framed_backfill "ontic.web.project.req.framed_backfill"

  @tag spec: @framed_backfill
  test "the Backfill has its steps, and a start names this machine", %{project: project} do
    Ontic.ToolsHelpers.seed!()
    view = open("/projects/#{project.slug}/backfill")
    render_async(view)

    for step <- ~w(#hs-sources #hs-backfill #hs-digest), do: assert(has_element?(view, step))

    for left_out <- ["#project-tabs", "#backfill-elsewhere", "#project-more", "#rail"],
        do: refute(has_element?(view, left_out))

    refute render(view) =~ "attic"

    folder = TestTmp.dir!("framed-notes")
    view |> element("#bf-kind-artifacts") |> render_click()
    assert has_element?(view, "#bf-source-value[placeholder$='on #{Instances.name()}']")
    view |> form("#bf-source-form", source: %{value: folder}) |> render_submit()
    render_async(view)
    assert has_element?(view, "#bf-source-0", Path.basename(folder))
    assert has_element?(view, "#bf-start", "Start backfill on #{Instances.name()}")

    view |> element("#bf-start") |> render_click()
    assert %Run{status: :starting} = Repo.get_by(Run, project_id: project.id)
    assert [%{"name" => ^folder}] = Sources.approved_list(project).sources
    assert has_element?(view, "#backfill-reading")
  end

  @tag spec: @framed_backfill
  test "a run that starts elsewhere is there by itself", %{project: project} do
    view = open("/projects/#{project.slug}/backfill?step=digest")
    assert has_element?(view, "#hs-digest[data-target]")
    refute has_element?(view, "#hs-backfill-lamp", "Running")

    {:ok, _run} =
      Ledger.transact({:system, :test}, "A run for the test", fn _change ->
        run = %Run{project_id: project.id, status: :running, started_at: DateTime.utc_now()}
        {:ok, Repo.insert!(run)}
      end)

    send(view.pid, {:ledger_changed, %{change_id: "c-1", tables: ["backfill_runs"]}})
    send(view.pid, :refresh)
    assert has_element?(view, "#hs-backfill-lamp", "Running")
    assert has_element?(view, "#hs-digest[data-target]")
  end

  @tag spec: @framed_backfill
  test "a project with a handover leads to that tab", %{project: project} do
    {:ok, project} = Projects.update(:owner, project, %{handover_from: "the old desk"})
    view = open("/projects/#{project.slug}/backfill")
    refute has_element?(view, "#hs-backfill")
    way = "#{prefix()}/projects/#{project.slug}?tab=handover"
    assert has_element?(view, "#project-tab-handover-open[href='#{way}']")
  end
end
