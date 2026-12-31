defmodule OnticWeb.LinkedTicketsTest do
  # /tickets with the boards of a linked machine. cedar is a stub that keeps 120 tickets.
  use OnticWeb.ConnCase, async: true, group: :logins

  @moduletag :web_pages

  import Phoenix.LiveViewTest
  import Ontic.ToolsHelpers, only: [put_env: 2]

  alias Ontic.Bw.Store
  alias Ontic.Fleet.Line
  alias Ontic.FleetStub

  defmodule BareBw do
    @behaviour Ontic.Bw
    @impl Ontic.Bw
    def run(_args), do: {:ok, "[]"}
    @impl Ontic.Bw
    def url(_path, _id), do: :bare
  end

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    put_env(Ontic.Bw, impl: BareBw)
    path = Path.join(Ontic.TestTmp.dir!("linked-page"), "here")
    board = %{path: path, slug: "here", name: "here", domain: :work}
    Store.put_for_test(board, [row(500, %{"title" => "Paint the shed"})])
    :ok
  end

  defp row(n, attrs) do
    Map.merge(
      %{
        "id" => "tr-#{n}",
        "title" => "Case #{n}",
        "status" => "open",
        "created" => "2026-12-01",
        "updated_at" => "2026-12-07T10:00:00.#{String.pad_leading("#{n}", 3, "0")}Z",
        "priority" => 2,
        "type" => "bug",
        "labels" => ["billing"]
      },
      attrs
    )
  end

  @board %{"slug" => "triage", "name" => "triage", "domain" => "work", "state" => "ready"}
  @lead %{"name" => "Triage PM", "slug" => "triage-pm"}

  defp cedar(
         %{
           request_path: "/peer/v1/operator/tickets",
           query_params: %{"domain" => "personal"}
         } = conn
       ) do
    empty = %{"boards" => [], "rows" => [], "total" => 0, "closed" => 0}
    Req.Test.json(conn, empty)
  end

  defp cedar(%{request_path: "/peer/v1/operator/tickets"} = conn) do
    %{"offset" => from, "limit" => limit} = params = conn.query_params
    all = for n <- 120..1//-1, do: row(n, %{"board" => "triage", "blockers" => []})
    # The ticket that is on the board here too.
    all = [row(500, %{"board" => "triage", "blockers" => []}) | all]
    found = Enum.filter(all, &String.contains?(&1["title"], params["q"] || ""))

    Req.Test.json(conn, %{
      "boards" => [@board |> Map.put("lead", @lead) |> Map.merge(conn.private[:board] || %{})],
      "rows" => Enum.slice(found, String.to_integer(from), String.to_integer(limit)),
      "total" => length(found),
      "closed" => 4,
      "types" => ["bug"],
      "labels" => ["billing"]
    })
  end

  defp cedar(%{request_path: "/peer/v1/operator/tickets/one"} = conn) do
    ticket =
      if conn.query_params["id"] in ~w(tr-6 tr-7) do
        row(7, %{
          "id" => conn.query_params["id"],
          "description" => "The **whole** story.",
          "comments" => [%{"author" => "Zuri", "text" => "Seen again."}],
          "blocks" => ["tr-8"],
          "body_loaded?" => true
        })
      end

    Req.Test.json(conn, %{
      "board" => @board,
      "ticket" => ticket,
      "blockers" => [],
      "titles" => %{"tr-8" => "Case 8"},
      "url" => if(ticket["id"] == "tr-7", do: "https://github.com/northwind/triage/tr-7")
    })
  end

  defp cedar(%{request_path: "/peer/v1/operator/tickets/history"} = conn),
    do: Req.Test.json(conn, %{"history" => [%{"intent" => "Opened it", "timestamp" => nil}]})

  defp cedar(%{request_path: "/peer/v1/operator/tickets/change"} = conn) do
    [owner | _] = Process.get(:"$callers", [self()]) |> Enum.reverse()
    change = conn.body_params
    send(owner, {:change, change})

    case change do
      %{"act" => "create"} ->
        Req.Test.json(conn, %{"id" => "tr-7"})

      %{"act" => "close", "id" => id} ->
        before = %{"action" => "close", "version" => "v1", "assignee" => "Zuri"}
        Req.Test.json(conn, %{"id" => id, "checkpoint" => before, "unblocked" => 2})

      %{"act" => "defer"} ->
        conn |> Plug.Conn.put_status(422) |> Req.Test.json(%{"error" => "cedar says no."})

      %{"act" => "reopen"} ->
        Req.Test.transport_error(conn, :timeout)

      %{"act" => "sync_board"} ->
        Req.Test.json(conn, %{})

      %{"act" => "board_domain"} ->
        conn |> Plug.Conn.put_status(422) |> Req.Test.json(%{"error" => "cedar kept it."})

      %{"id" => id} ->
        Req.Test.json(conn, %{"id" => id})
    end
  end

  # The project of tr-6 is a personal one.
  defp cedar(%{request_path: "/peer/v1/tickets/tr-" <> n} = conn) when n in ~w(6 7) do
    Req.Test.json(conn, %{
      "ref" => "tr-" <> n,
      "title" => "Case " <> n,
      "board" => "/srv/boards/triage",
      "board_key" => "k",
      "domain" => if(n == "6", do: "personal", else: "work")
    })
  end

  defp cedar(conn), do: Plug.Conn.send_resp(conn, 404, "")

  # `board` is what its Ontic says of the board besides.
  defp online!(capabilities, workers \\ [], board \\ %{}),
    do:
      FleetStub.online!(
        "cedar",
        %{"capabilities" => capabilities, "workers" => workers},
        &(&1 |> Plug.Conn.fetch_query_params() |> Plug.Conn.put_private(:board, board) |> cedar())
      )

  defp count(view),
    do:
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#ticket-rows > li")
      |> Enum.count()

  @tag spec: "ontic.web.shell.req.ask_about"
  test "with no PM a linked ticket asks that machine's Operator, at whichever slug it has" do
    asked = fn name, agents ->
      FleetStub.online!(name, %{"agents" => agents}, &cedar/1)
      OnticWeb.AskTicket.receiver(%{"board" => name <> "--triage", "id" => "tr-1"})
    end

    operator = %{"slug" => "operator", "name" => "Ontic Operator"}
    assert %{"slug" => "operator", "instance" => "cedar"} = asked.("cedar", [operator])

    # The owner had an agent of their own there, so the Operator kept its old slug.
    own = %{"slug" => "operator", "name" => "Phone operator"}
    old = %{"slug" => "diagnose", "name" => "Ontic Operator"}

    assert asked.("birch", [own, old]) ==
             %{"slug" => "diagnose", "name" => "Ontic Operator", "instance" => "birch"}

    assert asked.("aspen", []) == %{}
  end

  @tag spec: "ontic.web.shell.req.linked_tickets"
  test "a linked board lists, filters and pages beside the ones here", %{conn: conn} do
    online!(%{"tickets" => true})
    {:ok, view, _html} = live(conn, "/tickets")
    render_async(view)

    assert has_element?(view, "#tickets-board-cedar--triage", "triage on cedar")
    assert has_element?(view, "#ticket-row-here-tr-500", "Paint the shed")
    refute has_element?(view, "#ticket-row-cedar--triage-tr-500")
    assert has_element?(view, "#ticket-row-cedar--triage-tr-120", "triage on cedar")
    assert count(view) == 50
    assert render(view) =~ "4 closed tickets hidden"

    # Its PM is over there, and so is the message.
    view |> element("#ticket-cedar--triage-tr-120-ask") |> render_click()
    assert has_element?(view, "#shell-ask-title", "Ask Triage PM")
    assert has_element?(view, "#shell-ask-sheet", "About ticket tr-120 on cedar")
    view |> element("#shell-ask-close") |> render_click()

    view |> element("#show-more-tickets") |> render_click()
    render_async(view)
    assert count(view) == 100

    view |> element("#tickets-board-cedar--triage") |> render_click()
    render_async(view)
    refute has_element?(view, "#ticket-row-here-tr-500")
    refute has_element?(view, "#sync-ticket-board")
    assert has_element?(view, ~s|#new-ticket[href="/tickets/new"]|)

    view |> form("#ticket-filters", %{"filters" => %{"q" => "Case 11"}}) |> render_change()
    render_async(view)
    assert count(view) == 11

    view |> element("#tickets-board-here") |> render_click()
    render_async(view)
    assert count(view) == 0
    assert has_element?(view, "#tickets-board-cedar--triage")
  end

  @tag spec: "ontic.web.shell.req.linked_tickets"
  test "a machine that says when its tickets change is asked only then", %{conn: conn} do
    asks_again(conn, %{"protocol_version" => 3}, 0)
  end

  @tag spec: "ontic.web.shell.req.linked_tickets"
  test "an older Ontic does not say so and is asked every 30 seconds", %{conn: conn} do
    asks_again(conn, %{"protocol_version" => 2}, 1)
  end

  defp asks_again(conn, snapshot, polled) do
    test = self()
    snapshot = Map.put(snapshot, "capabilities", %{"tickets" => true})

    FleetStub.online!("cedar", snapshot, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)
      if conn.query_params["domain"] != "personal", do: send(test, {:asked, conn.request_path})
      cedar(conn)
    end)

    for {path, what} <- [{"/tickets", ""}, {"/tickets/cedar--triage/tr-7", "/one"}] do
      {:ok, view, _html} = live(conn, path)
      render_async(view)
      asked("/peer/v1/operator/tickets" <> what)

      for {message, times} <- [
            {:ask_linked_again, polled},
            {{:linked_tickets_changed, "cedar"}, 1},
            {{:linked_tickets_changed, "birch"}, 0}
          ] do
        send(view.pid, message)
        render_async(view)
        assert asked("/peer/v1/operator/tickets" <> what) == times
      end
    end
  end

  defp asked(path, times \\ 0) do
    receive do
      {:asked, ^path} -> asked(path, times + 1)
      {:asked, _other} -> asked(path, times)
    after
      0 -> times
    end
  end

  @tag spec: "ontic.web.shell.req.linked_tickets"
  test "a linked ticket reads with its body and history and offers no change", %{conn: conn} do
    online!(%{"tickets" => true})

    for path <- ["/tickets?ticket=cedar--triage:tr-7", "/tickets/cedar--triage/tr-7"] do
      {:ok, view, _html} = live(conn, path)
      render_async(view)
      assert has_element?(view, "#ticket-description strong", "whole")
      assert has_element?(view, "#ticket-comments", "Seen again.")

      assert has_element?(
               view,
               ~s|#ticket-detail a[href="/tickets/cedar--triage/tr-8"]|,
               "Case 8"
             )

      assert has_element?(view, "#ticket-open-github")

      for id <- ~w(ticket-worker ticket-actions ticket-editor),
          do: refute(has_element?(view, "#" <> id))

      view |> element("#toggle-ticket-history") |> render_click()
      render_async(view)
      assert has_element?(view, "#ticket-history", "Opened it")

      # An event that no button sends changes nothing and breaks nothing.
      render_click(view, "reopen-ticket", %{})
      render_click(view, "retry-ticket", %{})
      assert has_element?(view, "#ticket-detail")
    end

    {:ok, view, _html} = live(conn, "/tickets/cedar--triage/tr-9")
    render_async(view)
    assert has_element?(view, "#ticket-unavailable")
  end

  @tag spec: "ontic.web.shell.req.linked_tickets"
  test "Start worker opens the setup on the machine of the ticket", %{conn: conn} do
    Ontic.ToolsHelpers.seed!()
    worker = Ontic.Agents.get("worker")
    {:ok, _} = Ontic.Agents.update(:owner, worker, %{default_instance: "attic"}, worker.version)

    for {login, domain} <- [{"home", :personal}, {"desk", :work}],
        do: {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {:claude, login}, domain)

    online!(%{
      "tickets" => true,
      "harnesses" => ["claude"],
      "profiles" => %{"claude" => ["desk", "home"]}
    })

    {:ok, view, _html} = live(conn, "/tickets/cedar--triage/tr-7")
    render_async(view)
    start = "/workers?board=cedar--triage&start=worker&ticket=tr-7"
    assert has_element?(view, "#ticket-start-worker[href='#{start}']", "Start worker")

    {:ok, view, _html} =
      view |> element("#ticket-start-worker") |> render_click() |> follow_redirect(conn, start)

    render_async(view)
    assert has_element?(view, "#worker-setup", "Case 7")
    assert has_element?(view, "#worker-setup-machine", "cedar")
    # The ticket names the machine, so the Host saved for workers does not count.
    refute has_element?(view, "#worker-setup-machine-note", "Host saved")
    assert has_element?(view, "#worker-setup input[value='claude:desk'][checked]")

    # One that is not on GitHub has the button on its page too.
    {:ok, view, _html} = live(conn, "/tickets/cedar--triage/tr-6")
    render_async(view)

    # Personal work gets no work login by itself, as for a ticket here.
    {:ok, view, _html} =
      view |> element("#ticket-start-worker") |> render_click() |> follow_redirect(conn)

    render_async(view)
    assert has_element?(view, "#worker-setup input[value='claude:home'][checked]")
  end

  @tag spec: ["ontic.web.shell.req.linked_tickets", "ontic.web.shell.req.row_menus"]
  test "the menu of a linked row has Start worker until one runs there", %{conn: conn} do
    online!(%{"tickets" => true})

    open = fn workers ->
      Ontic.Fleet.Store.update("cedar", &put_in(&1.snapshot["workers"], workers))
      {:ok, view, _html} = live(conn, "/tickets")
      render_async(view)
      render_hook(view, "ctx_open", %{"row" => "ticket-card-cedar--triage-tr-120"})
      assert has_element?(view, "#tickets-ctx-menu", "Open ticket")
      view
    end

    start = "/workers?start=worker&ticket=tr-120&board=cedar--triage"
    view = open.([])
    assert has_element?(view, "#tickets-ctx-menu-start[href='#{start}']", "Start worker")

    worker = %{"ref" => "w-1", "ticket_id" => "tr-120", "board" => "triage", "state" => "running"}
    refute has_element?(open.([worker]), "#tickets-ctx-menu-start")
  end

  @tag spec: "ontic.web.shell.req.linked_tickets"
  test "a linked ticket names the worker that runs on it there", %{conn: conn} do
    worker = %{"ref" => "w-7", "ticket_id" => "tr-7", "board" => "triage", "state" => "running"}
    online!(%{"tickets" => true}, [worker])
    {:ok, view, _html} = live(conn, "/tickets/cedar--triage/tr-7")
    render_async(view)
    thread = "/instances/cedar/chat/w-7"
    assert has_element?(view, "#ticket-worker[href='#{thread}']", "Open worker thread")
    refute has_element?(view, "#ticket-start-worker")

    put = fn change ->
      Ontic.Fleet.Store.update(
        "cedar",
        &put_in(&1.snapshot["workers"], [Map.merge(worker, change)])
      )

      send(view.pid, :fleet_refreshed)
      render_async(view)
    end

    put.(%{"state" => "queued"})
    assert has_element?(view, "#ticket-worker[href='/workers#worker-cedar--w-7']", "Open worker")
    assert has_element?(view, "#ticket-worker-state", "Worker queued")

    # One on another board, and one that is done, are not the worker of this ticket.
    put.(%{"board" => "garden"})
    assert has_element?(view, "#ticket-start-worker")
    put.(%{"state" => "merged"})
    assert has_element?(view, "#ticket-start-worker")
  end

  @tag spec: "ontic.web.shell.req.linked_ticket_writes"
  test "a linked ticket changes on its own machine and says what came of it", %{conn: conn} do
    online!(%{"tickets" => true, "ticket_changes" => true})
    {:ok, view, _html} = live(conn, "/tickets/cedar--triage/tr-7")
    render_async(view)

    view |> element("#edit-ticket") |> render_click()
    view |> form("#ticket-edit", %{"ticket" => %{"title" => "Case seven"}}) |> render_submit()
    render_async(view)

    assert_received {:change, %{"act" => "edit", "board" => "triage", "domain" => "work"} = edit}
    assert %{"id" => "tr-7", "params" => %{"title" => "Case seven"}} = edit
    assert map_size(edit["params"]) == 1
    assert has_element?(view, "#ticket-info-toast", "Changes saved.")
    refute has_element?(view, "#ticket-edit")

    view |> form("#ticket-comment", %{"comment" => %{"text" => "Looks fine."}}) |> render_submit()
    render_async(view)
    assert_received {:change, %{"act" => "comment", "params" => %{"text" => "Looks fine."}}}

    # Labels change there. An older Ontic takes no dependency, so its picker is not drawn.
    view |> element("#edit-ticket-links", "Labels") |> render_click()
    refute has_element?(view, "#ticket-find-dependency")
    view |> form("#ticket-new-label", %{"label" => %{"name" => "urgent"}}) |> render_submit()
    render_async(view)
    assert_received {:change, %{"act" => "label", "params" => %{"add" => ["urgent"]}}}

    view |> element("#show-close-ticket") |> render_click()

    view
    |> form("#ticket-lifecycle-close", %{"lifecycle" => %{"reason" => ""}})
    |> render_submit()

    render_async(view)
    assert_received {:change, %{"act" => "close"}}
    assert has_element?(view, "#ticket-undo-toast", "Ticket closed. 2 tickets unblocked.")
    view |> element("#ticket-undo-toast button", "Undo") |> render_click()
    render_async(view)

    assert_received {:change,
                     %{"act" => "undo", "id" => "tr-7", "params" => %{"version" => "v1"}}}

    # A refusal, and a line that broke in the middle, never read as done.
    view |> element("#show-defer-ticket") |> render_click()
    until = %{"lifecycle" => %{"until" => "2027-01-05"}}
    view |> form("#ticket-lifecycle-defer", until) |> render_submit()
    render_async(view)
    assert has_element?(view, "#ticket-write-refused", "cedar says no.")
    refute has_element?(view, "#ticket-info-toast", "Ticket deferred.")
    render_click(view, "reopen-ticket", %{})
    render_async(view)
    assert has_element?(view, "#ticket-write-refused", "The change may be there already")
  end

  @tag spec: "ontic.web.shell.req.linked_ticket_writes"
  test "a dependency is searched and changed on the ticket's own machine", %{conn: conn} do
    online!(%{"tickets" => true, "ticket_changes" => true, "ticket_dependencies" => true})
    {:ok, view, _html} = live(conn, "/tickets/cedar--triage/tr-7")
    render_async(view)
    view |> element("#edit-ticket-links", "Labels and dependencies") |> render_click()

    find = &(view |> form("#ticket-find-dependency", dependency: %{q: &1}) |> render_change())
    find.("Case 11")
    render_async(view)
    refute has_element?(view, "#ticket-dependency-searched")
    assert has_element?(view, "#ticket-dep-add-blocker-menu [data-value=tr-110]", "Case 110")
    view |> element("#ticket-dep-add-blocker-menu [data-value=tr-11]") |> render_click()
    render_async(view)
    assert_received {:change, %{"act" => "dependency", "id" => "tr-7", "params" => params}}
    assert params == %{"action" => "add", "side" => "blocker", "other" => "tr-11"}
    assert has_element?(view, "#ticket-info-toast", "Dependencies updated.")

    # The ticket itself is no choice, and one that it blocks already can only be taken off.
    find.("Case 7")
    render_async(view)
    refute has_element?(view, "#ticket-dep-add-blocker-menu [data-value=tr-7]")
    find.("Nothing like it")
    render_async(view)
    assert has_element?(view, "#ticket-dependency-searched", "No tickets match.")
    blocked = "#ticket-dep-remove-blocked-menu [data-value=tr-8]"
    view |> element(blocked, "Case 8") |> render_click()
    render_async(view)

    assert_received {:change, %{"act" => "dependency", "params" => params}}
    assert params == %{"action" => "remove", "side" => "blocked", "other" => "tr-8"}
  end

  @tag spec: "ontic.web.shell.req.linked_tickets"
  test "a ticket of a machine that only connects here says why it cannot change", %{conn: conn} do
    FleetStub.peer!("cedar", %{enabled: false, they_connect: true})
    test = self()
    ticket = row(7, %{"description" => "The whole story.", "body_loaded?" => true})

    start_supervised!(
      {Task,
       fn ->
         Process.put(:"$callers", [test])
         Line.open("cedar", ["tickets", "ticket"])
         send(test, :open)
         answer_line(%{"board" => @board, "ticket" => ticket, "titles" => %{}})
       end}
    )

    assert_receive :open
    {:ok, view, _html} = live(conn, "/tickets/cedar--triage/tr-7")
    render_async(view)
    assert has_element?(view, "#ticket-description", "The whole story.")
    assert has_element?(view, "#ticket-read-only", "Change this ticket on cedar.")
    refute has_element?(view, "#ticket-editor")
  end

  defp answer_line(body) do
    receive do
      {:line_question, text} -> Line.take("cedar", Jason.decode!(text)["id"], 200, body)
    end

    answer_line(body)
  end

  describe "a linked board" do
    @describetag spec: "ontic.web.shell.req.linked_ticket_writes"

    @changes %{"tickets" => true, "ticket_changes" => true}

    defp cedar_board(conn, configured, domains) do
      online!(@changes, [], if(configured == nil, do: %{}, else: %{"configured" => configured}))
      Ontic.Fleet.Store.update("cedar", &Map.put(&1, :allowed_domains, domains))
      {:ok, view, _html} = live(conn, "/tickets?board=cedar--triage")
      render_async(view)
      view
    end

    test "syncs there, alone or picked among all boards", %{conn: conn} do
      view = cedar_board(conn, true, [:work])
      view |> element("#sync-ticket-board", "Sync board") |> render_click()
      render_async(view)
      assert_received {:change, %{"act" => "sync_board", "board" => "triage", "domain" => "work"}}
      assert has_element?(view, "#ticket-info-toast", "Board synced.")
      # A board of the configuration there has its domain there.
      refute has_element?(view, "#ticket-board-domain")

      {:ok, view, _html} = live(conn, "/tickets")
      render_async(view)
      assert has_element?(view, "#sync-ticket-board", "triage on cedar")
      assert has_element?(view, "#sync-ticket-board", "here")
    end

    test "that the owner added there changes its domain, over a link for both", %{conn: conn} do
      # cedar answers for work alone, whatever it is asked.
      view = cedar_board(conn, false, [:work, :personal])
      assert has_element?(view, "#ticket-board-domain")
      move = %{"board" => "cedar--triage", "domain" => "personal"}
      render_click(view, "domain-ticket-board", move)
      render_async(view)
      assert_received {:change, %{"act" => "board_domain", "params" => %{"to" => "personal"}}}
      assert has_element?(view, "#ticket-write-refused", "cedar kept it.")

      # Over a link for work the board could not come back.
      Ontic.Fleet.Store.update("cedar", &Map.put(&1, :allowed_domains, [:work]))
      {:ok, view, _html} = live(conn, "/tickets?board=cedar--triage")
      render_async(view)
      assert has_element?(view, "#sync-ticket-board")
      refute has_element?(view, "#ticket-board-domain")
    end

    test "of an older Ontic says to sync it there", %{conn: conn} do
      view = cedar_board(conn, nil, [:work])
      refute has_element?(view, "#sync-ticket-board")
      assert has_element?(view, "#ticket-board-no-sync", "cedar runs an older Ontic")
      render_click(view, "sync-ticket-board", %{"board" => "cedar--triage"})
      refute_received {:change, _}
    end
  end

  @tag spec: "ontic.web.shell.req.linked_ticket_writes"
  test "a new ticket goes on a linked board", %{conn: conn} do
    online!(%{"tickets" => true, "ticket_changes" => true})
    {:ok, view, _html} = live(conn, "/tickets?board=cedar--triage")
    render_async(view)
    assert has_element?(view, ~s|#new-ticket[href="/tickets/new?board=cedar--triage"]|)

    {:ok, view, _html} = live(conn, "/tickets/new?board=cedar--triage")
    render_async(view)
    assert has_element?(view, "#ticket-board-picker", "triage on cedar")
    fields = %{"title" => "Leak in the roof", "labels" => "billing, roof"}
    view |> form("#ticket-create", %{"ticket" => fields}) |> render_submit()
    render_async(view)

    assert_received {:change, %{"act" => "create", "board" => "triage", "params" => params}}
    assert %{"title" => "Leak in the roof", "labels" => ["billing", "roof"]} = params
    assert_patch(view, "/tickets?board=cedar--triage&ticket=cedar--triage%3Atr-7")
    render_async(view)
    assert has_element?(view, "#ticket-description strong", "whole")
    assert count(view) == 50
  end

  @tag spec: "ontic.web.shell.req.linked_tickets"
  test "an older Ontic and a machine out of reach say so, and the tickets here stay", %{
    conn: conn
  } do
    online!(%{})
    FleetStub.peer!("birch")
    {:ok, view, _html} = live(conn, "/tickets")
    render_async(view)
    assert has_element?(view, "#tickets-linked-cedar", "cedar runs an older Ontic")
    assert has_element?(view, "#tickets-linked-birch", "birch is offline")
    assert has_element?(view, "#ticket-row-here-tr-500")
    refute has_element?(view, "#tickets-loading")

    {:ok, view, _html} = live(conn, "/tickets/birch--triage/tr-1")
    render_async(view)
    assert has_element?(view, "#ticket-linked-unavailable", "birch is offline")
  end
end
