defmodule OnticWeb.LinkedProjectWorkTest do
  # The Work and Board tabs of a project that only the linked machine annex has.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.project.req.linked_project_work"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, Projects, Repo, ToolsHelpers}
  alias Ontic.Workers.{Commitment, Promise}
  alias OnticWeb.LinkedProjects

  @path "/instances/annex/projects/harbour"
  @watch "0197a000-0000-7000-8000-000000000004"
  @routine "0197a000-0000-7000-8000-000000000001"
  @board %{"slug" => "quay", "name" => "quay", "domain" => "work"}

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    ToolsHelpers.clean_secrets(%{})
    ToolsHelpers.seed!()
    :ok
  end

  defp work(fields \\ %{}) do
    Map.merge(
      %{
        "commitments" => [
          %{
            "id" => "c-1",
            "kind" => "promise",
            "summary" => "Look at the tide table",
            "status" => "open"
          }
        ],
        "proposals" => [
          %{"id" => "p-1", "ticket" => "qy-9", "title" => "Paint", "thread" => "harbour-pm"}
        ],
        "boards" => [Map.put(@board, "linked", true)],
        "linkable" => [%{"slug" => "crane", "name" => "crane", "domain" => "work"}],
        "unlisted" => ["sheds"],
        "watcher" => "agent:harbour-pm-id"
      },
      fields
    )
  end

  defp schedules do
    its = %{"slug" => "harbour", "name" => "Harbour"}
    watch = %{"id" => @watch, "kind" => "interval", "status" => "active", "domain" => "work"}
    watch = Map.merge(watch, %{"label" => "Look at the locks", "interval_seconds" => 3600})
    routine = %{"id" => @routine, "name" => "Morning tide", "domain" => "work"}
    routine = Map.merge(routine, %{"cron" => "30 8 * * 1-5", "enabled" => true})

    %{
      "watches" => [
        %{"watch" => watch, "name" => "Harbour PM", "project" => its},
        %{
          "watch" => %{watch | "id" => @routine, "label" => "Of another project"},
          "name" => "Plain",
          "project" => nil
        }
      ],
      "routines" => [%{"schedule" => routine, "agent" => "Harbour PM", "project" => its}]
    }
  end

  defp annex!(opts \\ []) do
    test = self()
    entry = %{"slug" => "harbour", "name" => "Harbour", "domain" => "work"}
    entry = Map.merge(entry, %{"repo" => "northwind/harbour", "lead" => nil})
    entry = Map.merge(entry, opts[:entry] || %{})
    caps = opts[:caps] || ~w(schedules project_work tickets ticket_changes)

    pr = %{
      "id" => "pw-1",
      "repo_slug" => "northwind/harbour",
      "pr_number" => 7,
      "domain" => "work",
      "project" => "harbour",
      "target_kind" => "agent",
      "target_ref" => "harbour-pm",
      "target_name" => "Harbour PM",
      "status" => "active"
    }

    snapshot =
      Map.merge(FleetStub.snapshot(), %{
        "leads" => [entry],
        "pr_watches" => [pr, %{pr | "id" => "pw-2", "project" => "else", "pr_number" => 8}],
        "capabilities" => Map.new(caps, &{&1, true})
      })

    FleetStub.online!("annex", snapshot, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {conn.method, conn.request_path, if(body != "", do: Jason.decode!(body))})
      gone = if opts[:gone], do: :atomics.get(opts[:gone], 1), else: 0

      case {conn.method, conn.request_path} do
        {"GET", "/peer/v1/operator/projects/harbour/work"} when gone > 0 ->
          conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => "no project harbour"})

        {"GET", "/peer/v1/projects/harbour"} when gone > 1 ->
          conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => "no project harbour"})

        {"GET", "/peer/v1/projects/harbour"} ->
          Req.Test.json(conn, Map.merge(entry, %{"workers" => [], "boards" => [@board]}))

        {"GET", "/peer/v1/operator/projects/harbour/work"} ->
          Req.Test.json(conn, opts[:work] || work())

        {"GET", "/peer/v1/operator/schedules"} ->
          Req.Test.json(conn, schedules())

        {"GET", "/peer/v1/operator/tickets"} ->
          Req.Test.json(conn, %{
            "boards" => [@board],
            "rows" => [],
            "total" => 0,
            "closed" => 0
          })

        {"GET", "/peer/v1/operator/projects"} ->
          conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => "not found"})

        {"POST", "/peer/v1/operator/projects/harbour/work"} ->
          send(test, {:doing, self()})
          if opts[:slow?], do: receive(do: (:go -> :ok))
          {status, json} = opts[:reply] || {200, %{"said" => "Synced quay."}}
          conn |> Plug.Conn.put_status(status) |> Req.Test.json(json)

        {"POST", "/peer/v1/operator/pr_watches/watch"} ->
          Req.Test.json(conn, %{"repo_slug" => "northwind/harbour", "pr_number" => 9})
      end
    end)
  end

  defp open!(conn, tab) do
    {:ok, view, _html} = live(conn, @path <> "?tab=#{tab}")
    # The project first, then what its tab has.
    render_async(view)
    render_async(view)
    view
  end

  @work "/peer/v1/operator/projects/harbour/work"

  test "Work has the pull requests, commitments, watches and routines of that machine", c do
    annex!()
    view = open!(c.conn, "work")
    assert has_element?(view, "#proj-pr-annex--pw-1", "northwind/harbour")
    refute has_element?(view, "#proj-pr-annex--pw-2")
    assert has_element?(view, "#commitment-card-c-1", "Look at the tide table")
    assert has_element?(view, "#proj-prop-p-1 a[href='/instances/annex/chat/harbour-pm']")
    assert has_element?(view, "#project-guards", "Look at the locks")
    assert has_element?(view, "#project-guards", "Morning tide")
    refute has_element?(view, "#project-guards", "Of another project")
    refute has_element?(view, "[id^=linked-silent]")

    view |> element("#commitment-done-c-1") |> render_click()
    assert_receive {"POST", @work, %{"act" => "done", "id" => "c-1"}}
    render_async(view)

    render_click(view, "open_pr_details", %{"id" => "annex--pw-1"})
    assert_redirect(view, "/prs?item=annex--pw-1")
  end

  test "Watch PR starts a watch there that wakes its PM", c do
    annex!()
    view = open!(c.conn, "work")
    view |> element("#linked-work-watch-pr") |> render_click()
    url = "https://github.com/northwind/harbour/pull/9"
    view |> element("#linked-watch-pr form") |> render_submit(%{"watch" => %{"pr_url" => url}})

    assert_receive {"POST", "/peer/v1/operator/pr_watches/watch",
                    %{"target_kind" => "agent", "target_ref" => "harbour-pm-id", "repo" => ^url}}

    render_async(view)
    assert render(view) =~ "Watching northwind/harbour #9."
    refute has_element?(view, "#linked-watch-pr")
  end

  test "Board has New ticket, Sync, Link, Unlink and Add", c do
    annex!(slow?: true)
    view = open!(c.conn, "tickets")

    assert has_element?(
             view,
             "#linked-board-new-annex--quay[href='/tickets/new?board=annex--quay']"
           )

    view |> element("#linked-board-sync-quay") |> render_click()
    assert has_element?(view, "#linked-board-sync-quay[disabled]", "Syncing")
    render_click(view, "linked-board", %{"act" => "unlink_board", "id" => "quay"})
    assert_receive {"POST", @work, %{"act" => "sync_board", "id" => "quay"}}
    assert_receive {:doing, there}
    send(there, :go)
    assert render_async(view) =~ "Synced quay."
    refute_received {"POST", @work, _the_second_tap}
    render_async(view)

    for {selector, act, id} <- [
          {"#linked-board-unlink-quay", "unlink_board", "quay"},
          {"#linked-board-link-crane", "link_board", "crane"},
          {"#linked-board-add-0", "add_board", "sheds"}
        ] do
      view |> element(selector) |> render_click()
      assert_receive {"POST", @work, %{"act" => ^act, "id" => ^id}}
      assert_receive {:doing, there}
      send(there, :go)
      render_async(view)
      render_async(view)
    end
  end

  test "what that machine refuses is said", c do
    annex!(reply: {422, %{"error" => "Could not sync quay."}})
    view = open!(c.conn, "tickets")
    view |> element("#linked-board-sync-quay") |> render_click()
    assert render_async(view) =~ "Could not sync quay."
  end

  test "what that machine does not show any more leaves the page", c do
    gone = :atomics.new(1, [])
    annex!(gone: gone)
    view = open!(c.conn, "work")
    assert has_element?(view, "#commitment-card-c-1")

    # Only out of reach, it keeps what it knew.
    online = Ontic.Fleet.Store.get("annex")
    Ontic.Fleet.Store.update("annex", &Map.put(&1, :status, :offline))
    view |> element("#tab-tickets") |> render_click()
    view |> element("#tab-work") |> render_click()
    render_async(view)
    assert has_element?(view, "#commitment-card-c-1")
    assert has_element?(view, "#linked-silent-0", "annex is out of reach")
    Ontic.Fleet.Store.update("annex", fn _away -> online end)

    # The commitments alone, then the whole project.
    :atomics.put(gone, 1, 1)
    view |> element("#tab-tickets") |> render_click()
    render_async(view)
    assert has_element?(view, "#linked-board-annex--quay", "0 open")
    refute has_element?(view, "#linked-board-sync-quay, #linked-board-link-crane")
    view |> element("#tab-work") |> render_click()
    render_async(view)
    refute has_element?(view, "#commitment-card-c-1, #proj-prop-p-1")

    :atomics.put(gone, 1, 2)
    send(view.pid, :read_linked_project)
    render_async(view)
    refute has_element?(view, "#linked-work, #tab-tickets")
    assert has_element?(view, "#remote-project-missing", "annex has no project harbour")
  end

  test "an older Ontic is named, and its page goes on working", c do
    annex!(caps: ~w(schedules tickets))
    FleetStub.older!("annex")
    view = open!(c.conn, "work")
    assert has_element?(view, "#linked-silent-0", "annex runs an older Ontic")
    assert has_element?(view, "#proj-pr-annex--pw-1")
    assert has_element?(view, "#project-guards", "Morning tide")
    refute has_element?(view, "#project-commitments")
    refute_received {"GET", @work, _none}

    view |> element("#tab-tickets") |> render_click()
    render_async(view)
    assert has_element?(view, "#linked-board-annex--quay")
    refute has_element?(view, "#linked-board-sync-quay, #linked-board-new-annex--quay")
  end

  test "a project that is only shared shows no more than its workers", c do
    annex!(entry: %{"shared" => true})
    view = open!(c.conn, "work")
    assert has_element?(view, "#remote-project-workers")
    refute has_element?(view, "#project-prs, #project-guards, [id^=linked-silent]")
    refute_received {"GET", @work, _none}
    refute_received {"GET", "/peer/v1/operator/schedules", _none}
  end

  test "one shared as a whole says where its watches and routines are", c do
    annex!(entry: %{"shared" => true, "whole" => true})
    view = open!(c.conn, "work")

    assert has_element?(
             view,
             "[id^=linked-silent]",
             "Watches and routines of this project are on annex."
           )

    refute has_element?(view, "#project-guards")
    refute_received {"GET", "/peer/v1/operator/schedules", _none}
  end

  @tag spec: "ontic.web.project.req.linked_work"
  test "Undo on the page of a project here holds the ticket", c do
    {:ok, project} = Projects.create(:owner, %{name: "Lighthouse", domain: :work})
    {:ok, pm} = Projects.Lead.ensure(:owner, project)

    row =
      Repo.insert!(%Commitment{
        project_id: project.id,
        owner_id: pm.id,
        board: "/made-up/lamp",
        ticket: "lp-1",
        revision: 1,
        instruction: "accept",
        outcome: "The lamp burns",
        source: "/chat/#{pm.slug}",
        request_id: "req-1",
        quote: "Start lp-1",
        approved: true,
        dispatch_after: DateTime.add(DateTime.utc_now(), 60)
      })

    {:ok, view, _html} = live(c.conn, ~p"/projects/#{project.slug}?tab=work")
    render_async(view)
    view |> element("#commitment-undo-" <> row.id) |> render_click()
    render_async(view)
    refute has_element?(view, "#commitment-card-" <> row.id)
  end

  test "a commitment reads the same here and over the link", c do
    {:ok, project} = Projects.create(:owner, %{name: "Lighthouse", domain: :work})

    promise =
      Repo.insert!(%Promise{
        project_id: project.id,
        domain: :work,
        summary: "Oil the lamp",
        next_action: "Ask the keeper",
        wake_trigger: :manual,
        status: :blocked
      })

    {:ok, answer} = LinkedProjects.answer(project.slug, [:work])
    annex!(work: answer |> Jason.encode!() |> Jason.decode!())

    {:ok, here, _html} = live(c.conn, ~p"/projects/#{project.slug}?tab=work")
    render_async(here)
    card = "#commitment-card-" <> promise.id
    there = open!(c.conn, "work")
    assert has_element?(there, card, "Ask the keeper")
    text = &(&1 |> element(card) |> render() |> LazyHTML.from_fragment() |> LazyHTML.text())
    assert text.(there) == text.(here)
  end
end
