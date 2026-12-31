defmodule OnticWeb.LinkedBoardTest do
  # The Board tab of a project on a linked machine, annex.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.Bw.Store
  alias Ontic.{FleetStub, Projects}
  alias OnticWeb.Peer.ReadController

  setup [:register_and_log_in_owner]

  setup do
    FleetStub.use_stub!()
    :ok
  end

  @board %{"slug" => "quay", "name" => "quay", "domain" => "work"}

  # annex has "harbour" with 60 open tickets. `fields` change what it says of the project.
  defp annex!(fields \\ %{"boards" => [@board]}) do
    test = self()

    entry = %{
      "slug" => "harbour",
      "name" => "Harbour",
      "domain" => "work",
      "repo" => "northwind/harbour"
    }

    snapshot =
      FleetStub.snapshot()
      |> Map.put("leads", [entry])
      |> Map.update("capabilities", %{"tickets" => true}, &Map.put(&1, "tickets", true))

    FleetStub.online!("annex", snapshot, fn conn ->
      case conn.request_path do
        "/peer/v1/projects/harbour" ->
          Req.Test.json(conn, Map.merge(Map.put(entry, "workers", []), fields))

        "/peer/v1/operator/tickets" ->
          send(test, {:asked, conn.query_params})

          if Ontic.Fleet.Store.get("annex").status == :online,
            do: Req.Test.json(conn, tickets(String.to_integer(conn.query_params["limit"]))),
            else: Req.Test.transport_error(conn, :closed)

        "/peer/v1/operator/tickets/one" ->
          berth = %{
            "id" => "qy-1",
            "title" => "Berth 1",
            "status" => "open",
            "description" => "Room for two boats."
          }

          Req.Test.json(conn, %{"board" => @board, "ticket" => berth, "blockers" => []})
      end
    end)
  end

  defp tickets(limit) do
    rows =
      for n <- 1..60,
          do: %{
            "id" => "qy-#{n}",
            "title" => "Berth #{n}",
            "status" => "open",
            "board" => "quay",
            "updated_at" => if(n == 60, do: DateTime.to_iso8601(DateTime.utc_now())),
            "blockers" => if(n == 2, do: ["qy-1"], else: [])
          }

    %{
      "boards" => [Map.put(@board, "state", "ready")],
      "rows" => Enum.take(rows, limit),
      "total" => 60,
      "closed" => 212,
      "types" => [],
      "labels" => []
    }
  end

  defp open!(conn, path) do
    {:ok, view, _html} = live(conn, path)
    # The project first, then its board.
    render_async(view)
    render_async(view)
    view
  end

  @tag spec: "ontic.web.project.req.linked_board"
  test "has the views, filters and tickets of the tab here, and one opens beside the list",
       %{conn: conn} do
    annex!()
    view = open!(conn, "/instances/annex/projects/harbour")
    refute_received {:asked, _nothing_before_the_tab_opens}
    view |> element("#tab-tickets", "Board") |> render_click()
    render_async(view)

    assert_received {:asked, %{"board" => "quay", "domain" => "work"}}
    assert has_element?(view, "#linked-board-annex--quay", "60 open, 212 closed")
    assert has_element?(view, "#ticket-view-recent[aria-current=true]", "1")
    assert has_element?(view, "#ticket-window")
    assert has_element?(view, "#ticket-row-annex--quay-qy-60", "Berth 60")

    view |> element("#ticket-view-blocked") |> render_click()
    assert has_element?(view, "#ticket-row-annex--quay-qy-2", "Berth 2")
    refute has_element?(view, "#ticket-row-annex--quay-qy-60")

    view |> element("#ticket-view-all") |> render_click()
    assert has_element?(view, "#ticket-filters")
    view |> element("#ticket-more", "Show more") |> render_click()
    assert has_element?(view, "#ticket-row-annex--quay-qy-59")

    view |> element("#ticket-row-annex--quay-qy-1") |> render_click()
    render_async(view)
    assert has_element?(view, "#ticket-panel #ticket-detail", "Room for two boats.")
    assert has_element?(view, "#ticket-full-ticket[href='/tickets/annex--quay/qy-1']")

    # annex goes away. What it said stays, with one sentence.
    Ontic.Fleet.Store.update("annex", &Map.put(&1, :status, :offline))
    send(view.pid, :fleet_refreshed)
    view |> element("#ticket-close-panel") |> render_click()
    view |> form("#ticket-filters", %{"bww" => %{"q" => "Berth"}}) |> render_change()
    render_async(view)
    assert has_element?(view, "#project-tickets [data-there-note]", "annex is offline")
    assert has_element?(view, "#ticket-row-annex--quay-qy-60")
  end

  @tag spec: "ontic.web.project.req.linked_board"
  test "a project with no board says so", %{conn: conn} do
    annex!(%{"boards" => []})
    view = open!(conn, "/instances/annex/projects/harbour?tab=tickets")
    assert has_element?(view, "#linked-board-empty", "no ticket board on annex")
  end

  @tag spec: "ontic.web.project.req.linked_board"
  test "an older Ontic, which names no boards, has no such tab", %{conn: conn} do
    annex!(%{})
    view = open!(conn, "/instances/annex/projects/harbour?tab=tickets")
    refute has_element?(view, "#tab-tickets")
    refute has_element?(view, "#project-tickets")
    assert has_element?(view, "#tab-overview[aria-selected=true]")
  end

  @tag spec: ["ontic.web.project.req.linked_board", "ontic.access.req.peer_read_api"]
  test "a machine names the boards of a project that the link serves, and no other" do
    root = "/linked-board/#{System.unique_integer([:positive])}"
    :ok = Store.put_for_test(%{path: root <> "/quay", domain: :work}, [])

    {:ok, project} =
      Projects.create(:owner, %{
        name: "Quay",
        slug: "quay-#{System.unique_integer([:positive])}",
        domain: :personal,
        workdir: root <> "/quay"
      })

    said = fn domains ->
      build_conn()
      |> assign(:peer_domains, domains)
      |> ReadController.project(%{"slug" => project.slug})
      |> json_response(200)
      |> Map.fetch!("boards")
    end

    assert said.([:work, :personal]) == [@board]
    assert said.([:personal]) == []
  end
end
