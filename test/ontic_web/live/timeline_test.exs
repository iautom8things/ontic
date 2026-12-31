defmodule OnticWeb.TimelineTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{Ontology, Projects, ToolsHelpers}
  alias Ontic.Ontology.Timeline

  setup :register_and_log_in_owner

  setup do
    ToolsHelpers.seed!()
  end

  @tag spec: [
         "ontic.web.project.req.routes",
         "ontic.web.project.req.timeline",
         "ontic.ontology.req.timeline_newest_first"
       ]
  test "the timeline handles empty projects, places the visit marker newest-first, and opens facts in place",
       %{conn: conn, triage: project, pm: pm} do
    empty_project = project!("Vendor audit")
    {:ok, empty_view, _html} = live(conn, ~p"/projects/#{empty_project.slug}?tab=timeline")
    render_async(empty_view)
    assert has_element?(empty_view, "#timeline-empty", "No decisions or fact changes yet.")
    refute has_element?(empty_view, "#timeline-visit")

    visit = ~U[2026-11-30 18:40:00.000000Z]
    ToolsHelpers.session!(pm, %{last_visit_at: visit})

    older =
      fact!(
        project,
        node!(project, :decision, "Keep polling"),
        "Every 60 seconds",
        ~U[2026-11-28 14:00:00Z]
      )

    newer =
      fact!(
        project,
        node!(project, :decision, "Check the retry"),
        "After a minute",
        ~U[2026-12-04 14:00:00Z]
      )

    other = project!("Cedar")
    outsider = fact!(other, node!(other, :decision, "Change the sidebar"), "After the release")

    {:ok, view, _html} = live(conn, ~p"/projects/#{project.slug}")
    assert has_element?(view, "#tab-overview[aria-selected=true]")
    view |> element("#tab-timeline") |> render_click()
    assert_patch(view, ~p"/projects/#{project.slug}?tab=timeline")
    render_async(view)
    assert has_element?(view, "#tab-timeline[aria-selected=true]")
    assert has_element?(view, "#tab-overview[aria-selected=false]")
    assert has_element?(view, "#tab-handover[aria-selected=false]")

    assert Enum.map(Timeline.list(project, last_visit_at: visit), & &1.kind) ==
             [:month, :decision, :visit, :month, :decision]

    assert entries(view) == ~w(month decision visit month decision)
    assert has_element?(view, "#timeline-visit", "You were here")

    for entry <- [newer, older] do
      assert has_element?(view, ~s(#timeline a[href$="#{entry.ref}"]))
    end

    assert has_element?(
             view,
             ~s(#timeline a[href$="#{older.ref}"] [data-kind=decision] [stroke-dasharray])
           )

    refute has_element?(view, ~s(#timeline a[href$="#{outsider.ref}"]))

    view |> element(~s(#timeline a[href$="#{older.ref}"])) |> render_click()
    assert has_element?(view, "#fact-panel")
    assert has_element?(view, "#tab-timeline[aria-selected=true]")
  end

  @tag spec: ["ontic.web.project.req.timeline", "ontic.ontology.req.timeline_newest_first"]
  test "corrections keep historical dated decisions, and confirm/undo show distinct actor entries",
       %{conn: conn, triage: project} do
    visit = DateTime.utc_now()
    effective_at = DateTime.add(visit, -30, :day)
    decision = node!(project, :decision, "Keep polling")
    original = fact!(project, decision, "Every 60 seconds", effective_at)

    assert {:ok, %{fact: corrected}} =
             Ontology.correct(:owner, original.id, %{value: "Every 5 minutes"})

    assert [change, marker, historical] =
             project
             |> Timeline.list(last_visit_at: visit)
             |> Enum.reject(&(&1.kind == :month))

    assert %{kind: :fact_change, fact: %{ref: ref, value: "Every 5 minutes"}} = change
    assert ref == corrected.ref
    assert DateTime.after?(change.at, visit)
    assert %{kind: :visit, at: ^visit} = marker
    assert %{kind: :decision, at: ^effective_at, fact: %{value: "Every 60 seconds"}} = historical

    fact = fact!(project, node!(project, :artifact, "Salesforce poller"), "Runs each minute.")
    {:ok, view, _html} = live(conn, ~p"/projects/#{project.slug}?tab=timeline&fact=#{fact.ref}")
    render_async(view)

    view |> element("#fact-confirm") |> render_click()
    view |> element("#fact-toast-undo") |> render_click()
    render_async(view)

    render_patch(view, ~p"/projects/#{project.slug}?tab=timeline")
    assert current_refs(view, fact.ref) == []

    render_patch(view, ~p"/projects/#{project.slug}?tab=timeline&fact=#{fact.ref}")
    render_async(view)
    assert length(current_refs(view, fact.ref)) == 3

    selector = ~s(#timeline a[href$="#{fact.ref}"] [data-who=person])

    assert view
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query(selector)
           |> Enum.map(&(LazyHTML.text(&1) |> String.split() |> Enum.drop(1))) ==
             [["You", "undid", "a", "change"], ["You", "confirmed"]]
  end

  @tag spec: ["ontic.web.project.req.timeline", "ontic.ontology.req.timeline_pages"]
  test "Show earlier appends the next forty entries from memory", %{
    conn: conn,
    triage: project
  } do
    node = node!(project, :artifact, "Project notes")
    for n <- 1..46, do: fact!(project, node, "Note #{n}")

    {:ok, view, _html} = live(conn, ~p"/projects/#{project.slug}?tab=timeline")
    render_async(view)
    first = timeline_ids(view)
    assert length(first) == 40
    assert Enum.all?(first, &String.starts_with?(&1, "tl-"))

    view |> element("#timeline-earlier") |> render_click()
    all = timeline_ids(view)
    assert length(all) == 47
    assert length(Enum.uniq(all)) == 47
    assert Enum.take(all, 40) == first
    refute has_element?(view, "#timeline-earlier")
  end

  defp current_refs(view, ref) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s(#timeline [data-fact-ref="#{ref}"][aria-current=true]))
    |> Enum.to_list()
  end

  defp timeline_ids(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#timeline > li")
    |> LazyHTML.attribute("id")
  end

  @tag spec: ["ontic.web.project.req.one_hop_map", "ontic.web.project.req.no_whole_graph"]
  test "the map folds nine tickets, stops at one hop, and clicking a linked node patches to it",
       %{conn: conn, triage: project} do
    decision = node!(project, :decision, "Poll every 60 seconds")
    center_fact = fact!(project, decision, "Keep the current schedule")
    tickets = for i <- 1..9, do: node!(project, :ticket, "Ticket #{i}")
    people = for i <- 1..4, do: node!(project, :person, "Person #{i}")
    runbook_1 = node!(project, :artifact, "Runbook 1")
    runbook_2 = node!(project, :artifact, "Runbook 2")
    Enum.each(tickets ++ people ++ [runbook_2], &relate!(project, decision, &1))
    link = relate!(project, decision, runbook_1)
    relate!(project, hd(people), node!(project, :artifact, "Second hop"))

    {:ok, view, _html} = live(conn, ~p"/projects/#{project.slug}?#{[fact: center_fact.ref]}")
    render_async(view)

    assert has_element?(
             view,
             ~s(#one-hop-map [data-map-center][aria-label="Poll every 60 seconds"])
           )

    assert has_element?(
             view,
             ~s(#one-hop-map [data-fold=tickets][aria-label="tickets, folded"]),
             "9 tickets"
           )

    assert count_nodes(view) == 7
    refute has_element?(view, ~s(#one-hop-map [aria-label="Second hop"]))
    assert has_element?(view, "#fact-links-h span", "15")

    view |> element(~s(#one-hop-map a[aria-label="Runbook 1"])) |> render_click()
    assert_patch(view, ~p"/projects/#{project.slug}?#{[fact: link.ref, node: runbook_1.id]}")
  end

  defp entries(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#timeline > li")
    |> LazyHTML.attribute("data-entry")
  end

  defp count_nodes(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#one-hop-map [data-map-node]")
    |> Enum.count()
  end

  defp project!(name) do
    {:ok, project} =
      Projects.create(:owner, %{name: name, slug: Projects.Project.slugify(name), domain: :work})

    project
  end

  defp node!(project, kind, name) do
    {:ok, node} = Ontology.create_node(:owner, %{project_id: project.id, kind: kind, name: name})
    node
  end

  defp fact!(project, node, text, at \\ DateTime.utc_now()) do
    {:ok, %{fact: fact}} =
      Ontology.assert({:system, :fixture}, %{
        project_id: project.id,
        subject_id: node.id,
        predicate: "note",
        value: text,
        valid_from: at
      })

    fact
  end

  defp relate!(project, node, object) do
    {:ok, %{fact: fact}} =
      Ontology.assert({:system, :fixture}, %{
        project_id: project.id,
        subject_id: node.id,
        predicate: "relates_to",
        object_id: object.id
      })

    fact
  end

  @tag spec: "ontic.web.shell.req.stamps"
  test "a change stands under its month on the reader's clock" do
    # New Year in Tokyo, and still December in New York.
    entries = [%{kind: :fact_change, at: ~U[2025-12-31 20:00:00Z]}]

    for {zone, month} <- [{"Asia/Tokyo", "January 2026"}, {"America/New_York", "December 2025"}] do
      Ontic.Stamp.configure(%{"zone" => zone})

      assert [%{kind: :month, at: at}, _change] =
               Ontic.Ontology.Timeline.decorate(entries, nil, false)

      assert Calendar.strftime(at, "%B %Y") == month
    end
  end
end
