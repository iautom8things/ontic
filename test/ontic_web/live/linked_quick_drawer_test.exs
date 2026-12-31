defmodule OnticWeb.LinkedQuickDrawerTest do
  # The quick tickets drawer with the boards of a linked machine. annex is a stub that has the
  # project Harbour with the board quay, and the board shed outside it.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.web.shell.req.bw_quick_drawer"

  import Phoenix.LiveViewTest

  alias Ontic.Bw.Store
  alias Ontic.FleetStub
  alias OnticWeb.BwQuickDrawer

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    path = Path.join(Ontic.TestTmp.dir!("linked-drawer"), "here")
    board = %{path: path, slug: "here", name: "here", domain: :work}

    here = [
      row("hr-1", "Paint the door", %{}),
      # The other machine has a ticket with this id on its shed.
      row("sh-2", "Oil the hinge", %{})
    ]

    Store.put_for_test(board, here)
    :ok
  end

  defp row(id, title, attrs) do
    Map.merge(
      %{
        "id" => id,
        "title" => title,
        "status" => "open",
        "created" => "2026-12-01",
        "updated_at" => DateTime.to_iso8601(DateTime.utc_now()),
        "priority" => 2,
        "type" => "task",
        "labels" => []
      },
      attrs
    )
  end

  @quay %{"slug" => "quay", "name" => "quay", "domain" => "work", "state" => "ready"}
  @shed %{@quay | "slug" => "shed", "name" => "shed"}

  defp rows do
    quay = %{"board" => "quay", "blockers" => []}
    shed = %{"board" => "shed", "blockers" => []}

    [
      row("qy-1", "Mend the crane", quay),
      row("qy-2", "Grease the crane", %{quay | "blockers" => ["qy-1"]}),
      row("qy-3", "Order rope", Map.put(quay, "defer_until", "2999-01-01")),
      row("sh-1", "Sort the tools", shed),
      row("sh-2", "Oil the saw", shed)
    ]
  end

  defp annex!(project \\ %{"boards" => [@quay]}) do
    test = self()
    entry = %{"slug" => "harbour", "name" => "Harbour", "domain" => "work"}

    snapshot =
      FleetStub.snapshot()
      |> Map.put("leads", [entry])
      |> Map.update("capabilities", %{"tickets" => true}, &Map.put(&1, "tickets", true))

    FleetStub.online!("annex", snapshot, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)

      case conn.request_path do
        "/peer/v1/projects/harbour" ->
          Req.Test.json(conn, entry |> Map.put("workers", []) |> Map.merge(project))

        "/peer/v1/operator/tickets" ->
          if conn.query_params["q"] == "slow" do
            send(test, {:asked, self()})
            receive do: (:never_sent -> :ok)
          end

          Req.Test.json(conn, page(conn.query_params))

        "/peer/v1/operator/tickets/one" ->
          Req.Test.json(conn, one(conn.query_params))

        _other ->
          Plug.Conn.send_resp(conn, 404, "")
      end
    end)
  end

  # "berth" stands in the description of qy-2 alone, which is not sent with a list.
  defp page(params) do
    found =
      Enum.filter(rows(), fn row ->
        params["board"] in [nil, row["board"]] and
          (params["q"] in [nil, ""] or String.contains?(row["title"], params["q"]) or
             (params["q"] == "berth" and row["id"] == "qy-2"))
      end)

    %{
      "boards" => [@quay, @shed],
      "rows" => found,
      "total" => length(found),
      "closed" => 0,
      "types" => [],
      "labels" => []
    }
  end

  defp one(%{"board" => "quay", "id" => "qy-1"}) do
    ticket = row("qy-1", "Mend the crane", %{"description" => "It creaks.", "blocks" => ["qy-2"]})
    answer = %{"blockers" => [], "titles" => %{"qy-2" => "Grease the crane"}, "url" => nil}
    Map.merge(answer, %{"board" => @quay, "ticket" => ticket})
  end

  defp one(_other), do: %{"ticket" => nil}

  defp open!(conn, path, refs) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    render_hook(view, "open_bw_drawer", %{"refs" => refs})
    render_async(view)
    view
  end

  defp shown?(view, id), do: has_element?(view, "#bwq-rows [id^=bwq-row-][id$=#{id}]")
  defp view!(view, name), do: view |> element("#bwq-view-#{name}") |> render_click()

  test "on a linked project it shows that project's tickets, the ones on screen first",
       %{conn: conn} do
    annex!()
    view = open!(conn, "/instances/annex/projects/harbour", ["qy-1", "sh-2", "no-1"])

    assert has_element?(view, "#bwq-scope-project[aria-checked=true]", "Harbour")
    assert has_element?(view, "#bwq-view-on_screen[aria-current=true]", "2")
    assert shown?(view, "qy-1")
    # The page is annex's, so the id on it is the one there, also of a board outside the project.
    assert has_element?(view, "#bwq-rows", "Oil the saw")
    refute has_element?(view, "#bwq-rows", "Oil the hinge")

    view!(view, "all")
    for id <- ~w(qy-1 qy-2 qy-3), do: assert(shown?(view, id))
    for id <- ~w(sh-1 sh-2 hr-1), do: refute(shown?(view, id))
    view!(view, "ready")
    assert shown?(view, "qy-1")
    for id <- ~w(qy-2 qy-3), do: refute(shown?(view, id))

    view |> element("#bwq-scope-all") |> render_click()
    render_async(view)
    view!(view, "all")
    for id <- ~w(qy-1 sh-1 hr-1), do: assert(shown?(view, id))
    # A ticket of both machines shows once, as the one here.
    assert has_element?(view, "#bwq-rows", "Oil the hinge")
    refute has_element?(view, "#bwq-rows", "Oil the saw")
  end

  test "a ticket there opens in the drawer, and the search looks there", %{conn: conn} do
    annex!()
    view = open!(conn, "/instances/annex/projects/harbour", ["qy-1"])

    view |> element("#bwq-rows [id^=bwq-row-][id$=qy-1]") |> render_click()
    render_async(view)
    assert has_element?(view, "#bwq-detail", "It creaks.")
    assert has_element?(view, "#bwq-detail", "Grease the crane")
    assert has_element?(view, "#bwq-full-ticket[href='/tickets/annex--quay/qy-1']")
    assert has_element?(view, "#bwq-start-worker[href*='board=annex--quay']")

    # The one it blocks is gone there by now.
    view |> element("#bwq-detail [id^=bwq-related-]") |> render_click()
    render_async(view)
    assert has_element?(view, "#bwq-detail", "annex has no such ticket any more.")

    view |> element("#bwq-back") |> render_click()
    view!(view, "all")
    view |> form("#bwq-filters", %{"bww" => %{"q" => "berth"}}) |> render_change()
    render_async(view)
    assert shown?(view, "qy-2")
    refute shown?(view, "qy-1")
  end

  test "a new search ends the question before it, on its way too", %{conn: conn} do
    annex!()
    view = open!(conn, "/instances/annex/projects/harbour", [])
    search = &(view |> form("#bwq-filters", %{"bww" => %{"q" => &1}}) |> render_change())
    search.("slow")
    assert_receive {:asked, pid}
    ref = Process.monitor(pid)
    search.("berth")
    assert_receive {:DOWN, ^ref, _, _, _}
  end

  test "a page of this machine keeps its own tickets first and has the others under All boards",
       %{conn: conn} do
    annex!()
    view = open!(conn, "/projects", ["sh-2", "qy-1"])
    assert has_element?(view, "#bwq-view-on_screen", "2")
    assert has_element?(view, "#bwq-rows", "Oil the hinge")
    assert shown?(view, "qy-1")
  end

  test "a machine that is away, or too old to name its boards, says so", %{conn: conn} do
    annex!(%{})
    view = open!(conn, "/instances/annex/projects/harbour", [])
    assert has_element?(view, "#bw-quick-drawer [data-there-note]", "annex runs an older Ontic")

    Ontic.Fleet.Store.update("annex", &Map.put(&1, :status, :offline))
    view |> element("#bwq-scope-all") |> render_click()
    render_async(view)
    assert has_element?(view, "#bw-quick-drawer [data-there-note]", "annex is offline")
    view!(view, "all")
    assert shown?(view, "hr-1")
  end

  test "a linked thread and a linked agent name the project there" do
    annex!()
    harbour = %{machine: "annex", slug: "harbour", name: "Harbour"}

    remote = &%{remote: %{instance: "annex", thread: &1}}
    thread = %{project: %{slug: "harbour", name: "Harbour", domain: :work}}
    assert BwQuickDrawer.project_for(remote.(thread)) == harbour
    none = %{harbour | slug: nil, name: nil}
    assert BwQuickDrawer.project_for(remote.(%{project: nil})) == none

    page = %{instance: "annex", slug: "harbour", live_action: :remote}
    assert BwQuickDrawer.project_for(page) == harbour
    page = %{instance: "annex", slug: "nobody", agent: nil}
    assert BwQuickDrawer.project_for(page) == none
  end
end
