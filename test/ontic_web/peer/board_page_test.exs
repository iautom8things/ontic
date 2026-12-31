defmodule OnticWeb.Peer.BoardPageTest do
  # The Board tab of a project of this machine in a frame on a linked one: the tab alone, with all
  # that it can do.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.project.req.framed_board"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, Instances, Projects}
  alias Ontic.Bw.Store
  alias Ontic.Fleet.Peer
  alias Ontic.Projects.BoardLinks

  setup do
    FleetStub.use_stub!()
    FleetStub.write_key!("annex", Ecto.UUID.generate(), :operator)
    # One more linked machine, which no page in a frame names.
    FleetStub.peer!("attic", %{status: :online, snapshot: FleetStub.snapshot()})

    entry = %{
      name: "annex",
      ssh_target: "me@annex",
      allowed_domains: ~w(work personal),
      whole_machine: true
    }

    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)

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

  defp open(path) do
    {:ok, view, _html} =
      build_conn()
      |> put_req_header("x-ontic-peer", "annex")
      |> put_req_header(
        "authorization",
        "Bearer " <> File.read!(Peer.key_path("annex", :operator))
      )
      |> put_req_header("x-ontic-domains", "work,personal")
      |> dispatch(OnticWeb.AgentEndpoint, :get, "/peer/v1/page" <> path)
      |> live()

    view
  end

  defp prefix, do: "/peer-ui/" <> Instances.name()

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
end
