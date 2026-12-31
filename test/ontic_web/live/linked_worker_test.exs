defmodule OnticWeb.LinkedWorkerTest do
  # The card of a worker on another of the owner's machines says and does what a card here does.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.workers.linked_card"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, ToolsHelpers}

  @card "#worker-annex--bw-c1"
  @read "/peer/v1/operator/workers/bw-c1"
  @watch_id "0193a0a0-0000-7000-8000-0000000000e1"

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    ToolsHelpers.seed!()
    :ok
  end

  defp worker(more),
    do:
      Map.merge(
        %{
          "ref" => "bw-c1",
          "title" => "Late parcels",
          "state" => "running",
          "stage" => "pr_open",
          "domain" => "work",
          "session_id" => "0193a0a0-0000-7000-8000-0000000000d4",
          "at" => "2026-12-09T08:00:00Z",
          "runs_on" => %{
            "harness" => "claude",
            "model" => "opus",
            "profile" => "spare",
            "account" => "Spare account",
            "domain" => "work"
          },
          "started" => %{"by" => "Parcels PM", "at" => "2026-12-09T08:00:00Z"},
          "pr" => 41,
          "board" => "parcels"
        },
        more
      )

  defp watch,
    do: %{
      "id" => @watch_id,
      "repo_slug" => "acme/parcels",
      "pr_number" => 41,
      "domain" => "work",
      "target_kind" => "worker",
      "target_ref" => "bw-c1",
      "status" => "active",
      "checks_state" => "failure",
      "inserted_at" => "2026-12-09T08:30:00Z"
    }

  defp answer(more \\ %{}),
    do:
      Map.merge(
        %{
          "ticket" => %{"status" => "open", "priority" => 2},
          "setup_problem" => "Its worktree setup reported a problem: no lockfile",
          "facts" => %{"worktree" => "late-parcels", "waiting" => [], "sessions" => 2},
          "retry" => nil
        },
        more
      )

  # annex with one worker. Each request goes to the test, and a read answers `answer`.
  defp annex!(worker, answer, more \\ %{}) do
    test = self()

    snapshot =
      FleetStub.snapshot()
      |> Map.merge(%{"workers" => [worker], "capabilities" => %{"worker_card" => true}})
      |> Map.merge(more)

    FleetStub.online!("annex", snapshot, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {conn.method, conn.request_path, if(body != "", do: Jason.decode!(body))})

      case {conn.method, conn.request_path} do
        {"GET", @read} when answer == nil -> Plug.Conn.send_resp(conn, 404, "{}")
        {"GET", @read} -> Req.Test.json(conn, answer)
        {"POST", _act} -> Req.Test.json(conn, %{"pair" => "Codex, home", "pr_number" => 41})
        _other -> Plug.Conn.send_resp(conn, 404, "{}")
      end
    end)
  end

  defp open!(conn) do
    {:ok, view, _html} = live(conn, "/workers")
    render_async(view)
    view
  end

  defp more(view) do
    view |> element(@card <> "-more summary") |> render_click()
    render_async(view)
  end

  test "it says who started it, its stage and its pull request, and links its ticket", %{
    conn: conn
  } do
    annex!(worker(%{}), answer(), %{"pr_watches" => [watch()]})
    view = open!(conn)
    assert has_element?(view, @card <> "-run", "Started by Parcels PM")
    assert has_element?(view, @card <> "-run", "Spare account")
    assert has_element?(view, @card <> "-track[data-stage=pr_open]")
    assert has_element?(view, @card <> "-pr", "Checks failing")
    assert has_element?(view, @card <> "-ticket[href='/tickets/annex--parcels/bw-c1']")
    # A list of cards asks for nothing before they open one.
    refute_received {"GET", @read, _}

    more(view)
    assert_receive {"GET", @read, _}
    assert has_element?(view, @card <> "-ticket-status", "Ticket open, P2")
    assert has_element?(view, @card <> "-setup-problem", "no lockfile")
    assert has_element?(view, @card <> "-details", "late-parcels")
    pr = "https://github.com/acme/parcels/pull/41"
    assert has_element?(view, @card <> "-details a[href='#{pr}']", "#41")

    view |> element(@card <> "-pr-unwatch") |> render_click()
    assert_receive {"POST", "/peer/v1/operator/pr_watches/stop", %{"watch_id" => @watch_id}}
  end

  test "Watch PR goes to that machine", %{conn: conn} do
    annex!(worker(%{}), answer())
    view = open!(conn)
    more(view)
    view |> element(@card <> "-pr-watch") |> render_click()

    assert_receive {"POST", "/peer/v1/operator/pr_watches/watch",
                    %{"target_kind" => "worker", "target_ref" => "bw-c1"}}

    render_async(view)
    assert render(view) =~ "annex watches PR #41"
  end

  test "one that hit its quota runs again on the login they pick there", %{conn: conn} do
    logins = [
      %{"harness" => "claude", "profile" => "work", "label" => "Claude, work", "headroom" => 80},
      %{"harness" => "codex", "profile" => "home", "label" => "Codex, home", "headroom" => 20}
    ]

    ended = worker(%{"state" => "ended_early", "end_reason" => "quota"})
    annex!(ended, answer(%{"retry" => %{"allowed" => logins, "refused" => []}}))
    view = open!(conn)
    render_async(view)
    assert has_element?(view, @card <> "-retry", "Retry on Claude, work")
    view |> form(@card <> "-retry-form", %{"pair" => "codex:home"}) |> render_change()
    view |> element(@card <> "-retry", "Retry on Codex, home") |> render_click()

    assert_receive {"POST", "/peer/v1/operator/workers/retry",
                    %{"harness" => "codex", "profile" => "home", "session_id" => _}}
  end

  test "an older machine has the card as before, and More details says to update it", %{
    conn: conn
  } do
    old =
      %{"state" => "ended_early", "end_reason" => "quota"}
      |> worker()
      |> Map.drop(~w(runs_on started pr board))

    annex!(old, nil, %{"capabilities" => %{}})
    view = open!(conn)
    refute has_element?(view, @card <> "-run")
    refute has_element?(view, @card <> "-ticket")
    assert has_element?(view, @card <> "-retry[phx-click=remote_retry]", "Retry")
    more(view)
    assert has_element?(view, @card <> "-details-note", "annex runs an older Ontic")
    refute_received {"GET", @read, _}
  end

  test "a read that fails says so, and opening it again asks again", %{conn: conn} do
    annex!(worker(%{}), nil)
    view = open!(conn)
    more(view)
    assert_receive {"GET", @read, _}
    assert has_element?(view, @card <> "-details-note", "annex did not send the details.")
    more(view)
    more(view)
    assert_receive {"GET", @read, _}
  end

  defp menu(view),
    do: render_hook(view, "ctx_open", %{"row" => "worker-annex--bw-c1", "x" => 9, "y" => 9})

  @tag spec: "ontic.web.shell.req.row_menus"
  test "its menu offers what the card can do, and Stop goes to its machine", %{conn: conn} do
    annex!(worker(%{}), answer(), %{"pr_watches" => [watch()]})
    view = open!(conn)
    rows = view |> element("#workers-menus") |> render() |> LazyHTML.from_fragment()
    assert [selector] = LazyHTML.attribute(rows, "data-rows")
    assert has_element?(view, "#workers-remote > " <> @card)
    assert selector =~ "#workers-remote > [id^=worker-]"
    assert has_element?(view, @card <> "-row-menu[data-row-menu]")

    menu(view)
    assert has_element?(view, "#workers-ctx-menu[data-opener='worker-annex--bw-c1']")
    assert has_element?(view, "#workers-ctx-open[href='/instances/annex/chat/bw-c1']")
    assert has_element?(view, "#workers-ctx-pr[href='https://github.com/acme/parcels/pull/41']")
    for part <- ~w(retry dismiss diff), do: refute(has_element?(view, "#workers-ctx-" <> part))
    view |> element("#workers-ctx-stop") |> render_click()
    assert_receive {"POST", "/peer/v1/operator/workers/stop", %{"ticket_ref" => "bw-c1"}}
  end

  @tag spec: "ontic.web.shell.req.row_menus"
  test "the menu of one that broke has Retry and Dismiss, and none of them while its machine is away",
       %{conn: conn} do
    ended = worker(%{"state" => "ended_early", "end_reason" => "crashed"})
    annex!(ended, answer())
    view = open!(conn)
    assert has_element?(view, "#workers-menus #workers-remote-stuck > " <> @card)
    menu(view)
    for part <- ~w(retry dismiss), do: assert(has_element?(view, "#workers-ctx-" <> part))
    refute has_element?(view, "#workers-ctx-stop")

    FleetStub.peer!("annex", %{
      status: :offline,
      snapshot: Map.merge(FleetStub.snapshot(), %{"workers" => [ended]})
    })

    view = open!(conn)
    menu(view)
    assert has_element?(view, "#workers-ctx-open")
    for part <- ~w(retry dismiss stop), do: refute(has_element?(view, "#workers-ctx-" <> part))
  end

  @tag spec: "ontic.web.shell.req.row_menus"
  test "its menu has Open diff once its machine says its folder is there", %{conn: conn} do
    annex!(worker(%{"diff" => true}), answer())
    view = open!(conn)
    menu(view)
    to = "/instances/annex/chat/bw-c1?diff=1"
    assert has_element?(view, "#workers-ctx-diff[href='#{to}']")
  end

  test "PR details opens the watch among the pull requests", %{conn: conn} do
    annex!(worker(%{}), answer(), %{"pr_watches" => [watch()]})
    view = open!(conn)
    more(view)
    to = "/prs?item=annex--" <> @watch_id
    assert has_element?(view, @card <> "-pr-details[href='#{to}']")
    {:ok, prs, _html} = live(conn, to)
    render_async(prs)
    assert has_element?(prs, "#prs-reveal[data-reveal*='annex']")
  end
end
