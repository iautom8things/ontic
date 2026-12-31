defmodule OnticWeb.LinkedProjectFactsTest do
  # The facts, the decisions and the archived threads of a project that only the linked machine
  # annex has.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.project.req.linked_facts"

  import Phoenix.LiveViewTest

  alias Ontic.FleetStub

  @page "/instances/annex/projects/harbour"
  @facts "/peer/v1/operator/projects/harbour/facts"
  @archived "/peer/v1/operator/projects/harbour/archived"
  @id "0197a000-0000-7000-8000-00000000000a"
  @seen "2026-12-30T09:00:00.000001Z"

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    :ok
  end

  defp row(statement, predicate) do
    %{
      "id" => @id,
      "ref" => "f-annex1",
      "statement" => statement,
      "value" => "six",
      "kind" => "note",
      "project" => "Harbour",
      "domain" => "work",
      "status" => "current",
      "review" => "unreviewed",
      "inserted_at" => @seen,
      "predicate" => predicate,
      "acts" => ["confirm", "correct", "retire"],
      "seen" => @seen
    }
  end

  defp annex!(opts \\ []) do
    test = self()
    entry = %{"slug" => "harbour", "name" => "Harbour", "domain" => "work", "lead" => nil}
    entry = Map.merge(entry, opts[:entry] || %{})
    caps = opts[:caps] || ~w(memory project_facts project_archived)

    snapshot =
      Map.merge(FleetStub.snapshot(), %{
        "leads" => [entry],
        "capabilities" => Map.new(caps, &{&1, true})
      })

    FleetStub.online!("annex", snapshot, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {conn.method, conn.request_path, conn.query_params})
      refuses = opts[:refuses] != nil and :atomics.get(opts[:refuses], 1) == 1

      case {conn.method, conn.request_path} do
        {"GET", "/peer/v1/projects/harbour"} ->
          Req.Test.json(conn, Map.merge(entry, %{"workers" => [], "boards" => []}))

        {"GET", path} when path in [@facts, @archived] and refuses ->
          conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => "no project harbour"})

        {"GET", @facts} ->
          rows =
            case conn.query_params do
              %{"q" => _words} -> []
              %{"tab" => "decisions"} -> [row("The gate opens at six", "agreement")]
              _facts -> [row("The crane is red", "note")]
            end

          rows = for row <- rows, do: %{row | "domain" => entry["domain"]}

          Req.Test.json(conn, %{"rows" => rows, "next" => nil})

        {"GET", @archived} ->
          thread = %{"id" => "th-old", "title" => "Paint the crane", "harness" => "claude"}
          newer = %{"id" => "th-new", "title" => nil, "harness" => "of-a-newer-ontic"}
          Req.Test.json(conn, %{"threads" => [thread, newer, %{"title" => "Without an id"}]})

        {"POST", "/peer/v1/operator/memory"} ->
          send(test, {:tapped, Jason.decode!(body)})
          Req.Test.json(conn, %{"change" => "c-1"})

        _other ->
          conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => "not found"})
      end
    end)
  end

  # The project first, then what its tab has.
  defp settle(view), do: for(_read <- 1..4, do: render_async(view))

  defp open!(conn, path) do
    {:ok, view, _html} = live(conn, path)
    settle(view)
    view
  end

  test "Overview has the facts and the archived threads, and a tap goes there", %{conn: conn} do
    annex!()
    view = open!(conn, @page)
    assert has_element?(view, "#linked-facts", "The crane is red")
    assert_received {"GET", @facts, %{"tab" => "facts"}}

    view |> element("#project-threads-archived", "Show 2 archived") |> render_click()
    old = "#project-threads-archived-list a[href='/instances/annex/chat/th-old']"
    assert has_element?(view, old, "Paint the crane")
    assert has_element?(view, "#project-thread-th-new", "Thread")

    view |> element("#linked-facts button[phx-click=open]") |> render_click()
    view |> element("#linked-fact-confirm") |> render_click()
    settle(view)
    assert_received {:tapped, %{"ask" => "confirm", "id" => @id, "seen" => @seen}}
    assert has_element?(view, "#linked-memory-said", "Confirmed on annex.")

    view |> element("#linked-facts-search") |> render_change(%{"q" => "tide"})
    settle(view)
    assert_received {"GET", @facts, %{"tab" => "facts", "q" => "tide"}}
    assert has_element?(view, "#linked-memory-empty", "annex has no facts that match.")
  end

  test "Decisions has the decisions of the project", %{conn: conn} do
    annex!()
    view = open!(conn, @page <> "?tab=truth")
    assert has_element?(view, "#tab-truth[aria-selected=true]", "Decisions")
    assert has_element?(view, "#linked-facts", "The gate opens at six")
    refute has_element?(view, "#project-threads-archived")

    # Another tab starts without the words of this one.
    view |> element("#linked-facts-search") |> render_change(%{"q" => "gate"})
    view |> element("#tab-overview") |> render_click()
    settle(view)
    assert has_element?(view, "#linked-facts", "The crane is red")
  end

  test "what that machine refuses leaves the page, and news reads no archive again", c do
    refuses = :atomics.new(1, [])
    annex!(refuses: refuses)
    view = open!(c.conn, @page)
    assert_received {"GET", @archived, _params}
    send(view.pid, :read_linked_project)
    settle(view)
    refute_received {"GET", @archived, _params}

    :atomics.put(refuses, 1, 1)
    view |> element("#linked-facts button[phx-click=open]") |> render_click()
    view |> element("#linked-fact-confirm") |> render_click()
    settle(view)
    assert has_element?(view, "#linked-memory-away", "no project harbour")
    refute render(view) =~ "The crane is red"

    view |> element("#tab-truth") |> render_click()
    settle(view)
    assert has_element?(view, "#linked-decisions-there", "what a change affects are on annex")
    view |> element("#tab-overview") |> render_click()
    settle(view)
    refute has_element?(view, "#project-threads-archived")
  end

  # Such an Ontic answers for all projects at once, so it is not asked.
  test "an older Ontic is named, and none of its other facts stand here", %{conn: conn} do
    annex!(caps: ["memory"])
    FleetStub.older!("annex")
    view = open!(conn, @page)

    assert has_element?(
             view,
             "#linked-memory-away",
             "annex runs an older Ontic, so its facts, decisions and archived threads are not shown."
           )

    refute has_element?(view, "#project-threads-archived")
    refute_received {"GET", "/peer/v1/operator/memory", _params}
  end

  test "a project that is only shared shows none of it", %{conn: conn} do
    annex!(entry: %{"shared" => true})
    view = open!(conn, @page)
    refute has_element?(view, "#linked-facts")
    refute has_element?(view, "#tab-truth")
    refute_received {"GET", @facts, _params}
    refute_received {"GET", @archived, _params}
  end

  @tag spec: "ontic.access.req.shared_project"
  test "one that its machine shares as a whole has its facts, and no setting of it", c do
    # The link serves work alone.
    entry = %{"shared" => true, "whole" => true, "archived" => true, "domain" => "personal"}
    annex!(entry: entry)
    decisions = open!(c.conn, @page <> "?tab=truth")
    assert has_element?(decisions, "#linked-facts", "The gate opens at six")
    view = open!(c.conn, @page)
    assert has_element?(view, "#linked-facts", "The crane is red")
    assert has_element?(view, "#project-threads-archived")
    for tab <- ~w(truth timeline tickets), do: assert(has_element?(view, "#tab-#{tab}"), tab)

    for id <- ~w(tab-worktrees tab-accounts tab-backfill remote-edit-project
                 remote-head-restore remote-menu-restore remote-menu-upload),
        do: refute(has_element?(view, "#" <> id), id)
  end
end
