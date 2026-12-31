defmodule OnticWeb.LinkedProjectTimelineTest do
  # The Timeline of a project that only the linked machine annex has.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.project.req.linked_timeline"

  import Phoenix.LiveViewTest

  alias Ontic.FleetStub

  @page "/instances/annex/projects/harbour"
  @timeline "/peer/v1/operator/projects/harbour/timeline"

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    :ok
  end

  defp entry(n, at, more \\ %{}) do
    Map.merge(
      %{
        "id" => "tl-c-#{n}",
        "kind" => "fact_change",
        "at" => at,
        "statement" => "The gate opens at #{n}",
        "by" => "agent",
        "name" => "Harbour PM",
        "ref" => "f-annex#{n}",
        "marks" => ["unreviewed", "of-a-newer-ontic"]
      },
      more
    )
  end

  defp annex!(opts \\ []) do
    test = self()
    project = %{"slug" => "harbour", "name" => "Harbour", "domain" => "work", "lead" => nil}
    project = Map.merge(project, opts[:project] || %{})
    caps = opts[:caps] || ~w(project_timeline)

    snapshot =
      Map.merge(FleetStub.snapshot(), %{
        "leads" => [project],
        "capabilities" => Map.new(caps, &{&1, true})
      })

    FleetStub.online!("annex", snapshot, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)

      case conn.request_path do
        "/peer/v1/projects/harbour" ->
          Req.Test.json(conn, Map.merge(project, %{"workers" => [], "boards" => []}))

        @timeline ->
          send(test, {:asked, conn.query_params["count"]})

          case opts[:answer].(conn.query_params["count"]) do
            {status, body} -> conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
            body -> Req.Test.json(conn, body)
          end

        _other ->
          conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => "not found"})
      end
    end)
  end

  defp settle(view), do: for(_read <- 1..4, do: render_async(view))

  defp open!(conn, path) do
    {:ok, view, _html} = live(conn, path)
    settle(view)
    view
  end

  defp kinds(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#timeline > li")
    |> LazyHTML.attribute("data-entry")
  end

  test "it reads as the one here, with the months and the last visit", %{conn: conn} do
    annex!(
      answer: fn count ->
        old = if count == "80", do: [entry(3, "2026-10-02T12:00:00Z")], else: []

        %{
          "entries" =>
            [
              entry(1, "2026-12-04T12:00:00.000001Z", %{"action" => "confirmed", "by" => "owner"}),
              entry(2, "2026-11-20T12:00:00Z", %{"kind" => "decision"}),
              entry(9, "2026-11-19T12:00:00Z", %{"kind" => "of-a-newer-ontic"})
            ] ++ old,
          "visit" => "2026-11-30T12:00:00Z",
          "more" => count == "40"
        }
      end
    )

    view = open!(conn, @page)
    refute_received {:asked, _count}
    view |> element("#tab-timeline") |> render_click()
    settle(view)
    assert has_element?(view, "#tab-timeline[aria-selected=true]", "Timeline")
    assert_received {:asked, "40"}

    assert kinds(view) == ~w(month fact_change visit month decision)
    assert has_element?(view, "#tl-c-1", "You confirmed")
    assert has_element?(view, "#tl-c-1", "The gate opens at 1")
    assert has_element?(view, "#timeline-visit", "You were here")
    # A fact that only that machine has opens beside the tab.
    assert has_element?(view, "#tl-c-1 a[href='#{@page}?tab=timeline&fact=f-annex1']")

    view |> element("#timeline-earlier") |> render_click()
    settle(view)
    assert_received {:asked, "80"}
    assert kinds(view) == ~w(month fact_change visit month decision month fact_change)
    refute has_element?(view, "#timeline-earlier")

    # Only the open tab is asked for.
    view |> element("#tab-overview") |> render_click()
    settle(view)
    refute has_element?(view, "#timeline")
  end

  test "what a machine answers is what the page reads, and a fact both have opens here", %{
    conn: conn
  } do
    %{triage: project} = Ontic.ToolsHelpers.seed!()
    thing = %{kind: "decision", name: "Gate", project_id: project.id, domain: project.domain}
    {:ok, node} = Ontic.Ontology.create_node(:owner, thing)
    about = %{subject_id: node.id, predicate: "note", project_id: project.id}
    {:ok, %{fact: fact}} = Ontic.Ontology.assert(:owner, Map.put(about, :value, "Opens at six"))
    {:ok, _} = Ontic.Ontology.confirm(:owner, fact.id)

    annex!(
      answer: fn count ->
        {:ok, json} = OnticWeb.LinkedTimeline.answer(project.slug, count, [:work, :personal])
        json |> Jason.encode!() |> Jason.decode!()
      end
    )

    view = open!(conn, @page <> "?tab=timeline")
    assert "decision" in kinds(view)
    assert has_element?(view, "#timeline a[href='/memory?fact=#{fact.ref}']", "Opens at six")
    assert has_element?(view, "#timeline li", "You confirmed")
  end

  test "a project without changes says so", %{conn: conn} do
    annex!(answer: fn _count -> %{"entries" => [], "more" => false, "visit" => nil} end)
    view = open!(conn, @page <> "?tab=timeline")
    assert has_element?(view, "#timeline-empty", "No decisions or fact changes yet.")
  end

  test "a refusal clears what stood there, and silence does not", %{conn: conn} do
    now = :atomics.new(1, [])

    annex!(
      answer: fn _count ->
        case :atomics.get(now, 1) do
          0 -> %{"entries" => [entry(1, "2026-12-04T12:00:00Z")], "more" => true, "visit" => nil}
          1 -> {500, %{"error" => "broken"}}
          2 -> {404, %{"error" => "no project harbour"}}
        end
      end
    )

    view = open!(conn, @page <> "?tab=timeline")
    assert has_element?(view, "#tl-c-1")

    :atomics.put(now, 1, 1)
    view |> element("#timeline-earlier") |> render_click()
    settle(view)
    assert has_element?(view, "#tl-c-1")
    assert has_element?(view, "#linked-timeline-silent")

    :atomics.put(now, 1, 2)
    view |> element("#timeline-earlier") |> render_click()
    settle(view)
    refute has_element?(view, "#tl-c-1")
    assert has_element?(view, "#linked-timeline-silent")
  end

  test "an older Ontic is named and not asked", %{conn: conn} do
    annex!(caps: [], answer: fn _count -> %{} end)
    FleetStub.older!("annex")
    view = open!(conn, @page <> "?tab=timeline")
    assert has_element?(view, "#linked-timeline-silent", "so its Timeline entries are not shown.")
    refute_received {:asked, _count}
  end

  test "a project that is only shared has no such tab", %{conn: conn} do
    annex!(project: %{"shared" => true}, answer: fn _count -> %{} end)
    view = open!(conn, @page <> "?tab=timeline")
    refute has_element?(view, "#tab-timeline")
    refute has_element?(view, "#linked-timeline")
    refute_received {:asked, _count}
  end
end
