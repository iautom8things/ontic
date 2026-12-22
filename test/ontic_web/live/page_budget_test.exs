defmodule OnticWeb.PageBudgetTest do
  # Lightweight SQL-bound smoke checks across core routes so N+1 regressions
  # and SQL-during-render bugs fail fast without brittle HTML/byte ceilings.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.ToolsHelpers
  alias OnticWeb.PageBudget

  @sql_ceiling 80

  setup :register_and_log_in_owner

  setup do
    ToolsHelpers.seed!()
    :ok
  end

  @tag spec: [
         "ontic.web.project.req.page_budget",
         "ontic.web.shell.req.live_rail",
         "ontic.web.shell.req.active_state",
         "ontic.web.shell.req.places_dock",
         "ontic.web.shell.req.palette",
         "ontic.web.project.req.form_domain_refusal",
         "ontic.ontology.req.signed_truth",
         "ontic.platform.versioned_settings",
         "ontic.web.shell.req.usage_page",
         "ontic.web.shell.req.schedules_page"
       ]
  test "home and project pages mount with bounded SQL and zero render SQL", %{conn: conn} do
    for {path, selector} <- [
          {"/", "#main"},
          {"/projects", "#main"},
          {"/projects/triage", "#main"}
        ] do
      {view, cost} = PageBudget.open(conn, path)
      assert has_element?(view, selector)
      assert cost.dead.render_sql == 0
      assert cost.connected.render_sql == 0
      assert cost.dead.sql <= @sql_ceiling, "#{path} dead sql: #{cost.dead.sql}"
      assert cost.connected.sql <= @sql_ceiling, "#{path} connected sql: #{cost.connected.sql}"
    end
  end

  @tag spec: [
         "ontic.web.threads.req.page_budget",
         "ontic.web.threads.req.subagent_transcript",
         "ontic.web.threads.req.side_chat",
         "ontic.git_diff.budget"
       ]
  test "thread and utility pages mount with bounded SQL and zero render SQL", %{conn: conn} do
    for {path, selector} <- [
          {"/chat/triage-pm", "#entries"},
          {"/usage", "#main"},
          {"/schedules", "#main"}
        ] do
      {view, cost} = PageBudget.open(conn, path)
      assert has_element?(view, selector)
      assert cost.dead.render_sql == 0
      assert cost.connected.render_sql == 0
      assert cost.dead.sql <= @sql_ceiling, "#{path} dead sql: #{cost.dead.sql}"
      assert cost.connected.sql <= @sql_ceiling, "#{path} connected sql: #{cost.connected.sql}"
    end
  end
end
