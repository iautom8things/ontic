defmodule OnticWeb.LinkedNotListedTest do
  # A page that has only this machine's rows names the linked machines it leaves out.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.not_listed"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, Projects, ToolsHelpers}

  @pages [
    {"/agents", "agents", "Agents"},
    {"/sessions", "sessions", "Sessions"},
    {"/memory", "memory", "Facts, decisions and people kept only"},
    {"/evals", "studio", "Experiments and sweeps"},
    # A machine that says how its updater stands has its own row.
    {"/updates", "updates", "Updates"},
    {"/schedules", "maintenance", "Maintenance jobs"}
  ]

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    ToolsHelpers.seed!()
    :ok
  end

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  test "each page says which linked machines it leaves out, and nothing without one", %{
    conn: conn
  } do
    # A machine that is switched off here counts as not linked.
    FleetStub.peer!("birch", %{enabled: false})

    for {path, id, _what} <- @pages,
        do: refute(has_element?(open(conn, path), "##{id}-not-listed"), path)

    for name <- ~w(annex cedar),
        do: FleetStub.peer!(name, %{status: :online, snapshot: FleetStub.snapshot()})

    for {path, id, what} <- @pages do
      line = "#{what} on annex and cedar are not listed here."
      assert has_element?(open(conn, path), "##{id}-not-listed", line), path
    end
  end

  test "the search says it under its results", %{conn: conn} do
    FleetStub.peer!("cedar", %{status: :online, snapshot: FleetStub.snapshot()})
    view = open(conn, "/agents")
    render_click(view, "palette-search", %{"q" => "triage"})
    render_async(view)

    line =
      "Agents, tickets, facts, sessions, skills and MCP servers on cedar are not listed here."

    assert has_element?(view, "#palette-not-listed", line)
  end

  test "a project's tabs name the machines that have it, and no other", %{conn: conn} do
    repo = "owner/tree-#{System.unique_integer([:positive])}"
    {:ok, project} = Projects.create(:owner, %{name: "Orchard", domain: :work, repo_key: repo})
    entry = &%{"slug" => &1, "name" => "Trees", "domain" => "work", "repo" => &2, "lead" => nil}
    has = &Map.put(FleetStub.snapshot(), "leads", [&1])
    FleetStub.peer!("cedar", %{status: :online, snapshot: has.(entry.("trees", repo))})
    # What birch has under the same slug is another project, and annex does not say.
    other = entry.(project.slug, "owner/else")
    FleetStub.peer!("birch", %{status: :online, snapshot: has.(other)})
    FleetStub.peer!("annex", %{status: :online, snapshot: %{}})

    for {tab, id, what} <- [
          {"tickets", "boards", "Boards"},
          {"worktrees", "worktrees", "Worktrees"},
          {"truth", "facts", "Facts and decisions"}
        ] do
      view = open(conn, ~p"/projects/#{project.slug}?tab=#{tab}")
      line = "#{what} on cedar are not listed here."
      assert has_element?(view, "#project-#{id}-not-listed", line)
    end
  end
end
