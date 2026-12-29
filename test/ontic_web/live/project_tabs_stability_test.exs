defmodule OnticWeb.ProjectTabsStabilityTest do
  # What a tab loads renders below #project-tabs, so the tabs never move.
  use OnticWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Ontic.{Ontology, Threads}

  @moduletag :web_pages

  setup :register_and_log_in_owner

  @tag spec: ["ontic.web.project.req.routes", "ontic.web.project.req.threads"]
  test "nothing above the tabs changes while Overview loads or on a tab click", %{conn: conn} do
    %{triage: triage} = Ontic.ToolsHelpers.seed!()
    {:ok, thread} = Threads.create(triage, %{title: "Tide windows"}, by: :owner)

    {:ok, node} =
      Ontology.create_node(:owner, %{kind: :decision, name: "Tides", project_id: triage.id})

    {:ok, _} =
      Ontology.assert({:system, :fixture}, %{
        subject_id: node.id,
        predicate: "note",
        value: "The feed refreshes every ten minutes",
        project_id: triage.id,
        sources: []
      })

    {:ok, view, loading} = live(conn, ~p"/projects/triage")
    assert loading =~ "project-tab-loading"
    head = above_tabs(loading)
    assert head =~ "project-head"

    assert view |> render_async() |> above_tabs() == head
    assert has_element?(view, "#project-tabs ~ #project-threads #project-thread-#{thread.id}")
    assert has_element?(view, "#project-tabs ~ details #stat-unreviewed")

    for tab <- ~w(work tickets worktrees timeline overview) do
      assert view |> element("#tab-#{tab}") |> render_click() |> above_tabs() == head
      assert view |> render_async() |> above_tabs() == head
      assert has_element?(view, "#tab-#{tab}[aria-selected=true]")
    end

    render_patch(view, ~p"/projects/triage?review=unreviewed")
    assert view |> render_async() |> above_tabs() == head
    assert has_element?(view, "#project-tabs ~ div #project-stats")
    assert has_element?(view, "#project-threads")
  end

  # The page's blocks that stand before the tabs.
  defp above_tabs(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[data-page=work] > *")
    |> Enum.take_while(&(LazyHTML.attribute(&1, "id") != ["project-tabs"]))
    |> Enum.map_join(&LazyHTML.to_html/1)
  end
end
