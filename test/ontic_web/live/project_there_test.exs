defmodule OnticWeb.ProjectThereTest do
  # The Board tab and the Artifacts of a project that linked machines have too.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, Ontology, Projects, ToolsHelpers}

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    ToolsHelpers.seed!()
    repo = "owner/tree-#{System.unique_integer([:positive])}"
    {:ok, project} = Projects.create(:owner, %{name: "Orchard", domain: :work, repo_key: repo})
    %{project: project, repo: repo}
  end

  # cedar calls the project "trees" and answers by path.
  defp cedar!(repo, answers, capabilities \\ %{"tickets" => true, "artifacts" => true}) do
    entry = %{"slug" => "trees", "name" => "Trees", "domain" => "work", "repo" => repo}
    snapshot = Map.merge(FleetStub.snapshot(), %{"leads" => [Map.put(entry, "lead", nil)]})
    snapshot = Map.put(snapshot, "capabilities", capabilities)
    test = self()

    FleetStub.online!("cedar", snapshot, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)
      send(test, {:asked, conn.request_path, conn.query_params})

      case answers[conn.request_path] do
        nil -> conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{error: "No."})
        answer when is_function(answer) -> sent(conn, answer.(conn.query_params))
        answer -> sent(conn, answer)
      end
    end)
  end

  defp sent(conn, {status, body}),
    do: conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)

  defp sent(conn, body), do: Req.Test.json(conn, body)

  @board %{"slug" => "grove", "name" => "grove", "domain" => "work"}

  defp tickets(%{"limit" => limit}) do
    rows =
      for n <- 1..60,
          do: %{"id" => "gr-#{n}", "title" => "Tree #{n}", "status" => "open", "board" => "grove"}

    %{
      "boards" => [Map.put(@board, "state", "ready")],
      "rows" => Enum.take(rows, String.to_integer(limit)),
      "total" => 60,
      "closed" => 3
    }
  end

  defp boards(boards) do
    %{
      "/peer/v1/projects/trees" => boards,
      "/peer/v1/operator/tickets" => &tickets/1
    }
  end

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view, 5_000)
    view
  end

  describe "the Board tab" do
    @describetag spec: "ontic.web.project.req.boards_there"

    test "has the boards of the other machine below its own", c do
      cedar!(c.repo, boards(%{"boards" => [@board]}))
      view = open(c.conn, ~p"/projects/#{c.project.slug}?tab=tickets")
      assert has_element?(view, "#boards-there-line", "The boards on cedar are below.")
      refute has_element?(view, "#project-boards-not-listed")

      assert has_element?(
               view,
               "#boards-there-cedar #linked-board-cedar--grove",
               "60 open, 3 closed"
             )

      assert has_element?(view, "#linked-board-cedar--grove", "cedar")
      assert has_element?(view, "a[href='/tickets/cedar--grove/gr-2']")
      refute has_element?(view, "a[href='/tickets/cedar--grove/gr-60']")
      # This machine's own part is still there.
      assert has_element?(view, "#project-tickets #project-bw-workbench")

      view |> element("#linked-board-more-cedar--grove") |> render_click()
      render_async(view, 5_000)
      assert has_element?(view, "a[href='/tickets/cedar--grove/gr-60']")
    end

    test "is asked only once the tab opens", c do
      cedar!(c.repo, boards(%{"boards" => [@board]}))
      open(c.conn, ~p"/projects/#{c.project.slug}")
      refute_received {:asked, "/peer/v1/operator/tickets", _params}
    end

    test "says why boards are missing, and nothing of a project that is only shared", c do
      path = ~p"/projects/#{c.project.slug}?tab=tickets"
      says = start_supervised!({Agent, fn -> %{"boards" => []} end})
      cedar!(c.repo, boards(fn _params -> Agent.get(says, & &1) end))
      assert has_element?(open(c.conn, path), "#linked-board-empty-cedar", "no ticket board")

      Agent.update(says, fn _boards -> %{} end)
      assert has_element?(open(c.conn, path), "#boards-there-note-cedar", "Update it there.")

      Agent.update(says, fn _older -> %{"boards" => [], "shared" => true} end)
      view = open(c.conn, path)
      refute has_element?(view, "#boards-there")
      refute has_element?(view, "#boards-there-line")

      Ontic.Fleet.Store.update("cedar", &Map.put(&1, :status, :offline))
      view = open(c.conn, path)
      assert has_element?(view, "#boards-there-note-cedar", "cedar is out of reach")
      refute has_element?(view, "#boards-there-cedar", "Asking cedar")
    end
  end

  describe "tickets that came before" do
    @describetag spec: "ontic.web.project.req.boards_there"

    setup c do
      says = start_supervised!({Agent, fn -> %{} end})
      ask = fn path, usual -> Agent.get(says, &Map.get(&1, path, usual)) end

      cedar!(c.repo, %{
        "/peer/v1/projects/trees" => fn _params -> ask.(:project, %{"boards" => [@board]}) end,
        "/peer/v1/operator/tickets" => fn params -> ask.(:tickets, tickets(params)) end
      })

      view = open(c.conn, ~p"/projects/#{c.project.slug}?tab=tickets")
      assert has_element?(view, "a[href='/tickets/cedar--grove/gr-2']")

      again = fn answers ->
        Agent.update(says, fn _before -> answers end)
        send(view.pid, :read_boards_there)
        render_async(view, 5_000)
      end

      %{view: view, again: again}
    end

    test "go when the machine refuses the project", %{view: view, again: again} do
      again.(%{project: {403, %{"error" => "Ask there first."}}})
      assert has_element?(view, "#boards-there-note-cedar", "Ask there first.")
      refute has_element?(view, "#boards-there [id^='linked-board-']")

      again.(%{})
      assert has_element?(view, "a[href='/tickets/cedar--grove/gr-2']")
      refute has_element?(view, "#boards-there-note-cedar")
    end

    test "go when it refuses the board", %{view: view, again: again} do
      again.(%{tickets: {422, %{"error" => "You may not see those tickets."}}})
      assert has_element?(view, "#linked-board-failed-cedar--grove", "You may not see")
      refute has_element?(view, "a[href='/tickets/cedar--grove/gr-2']")
      refute has_element?(view, "#linked-board-cedar--grove", "60 open")
    end

    test "stay while it has a fault", %{view: view, again: again} do
      again.(%{project: {500, %{}}})
      assert has_element?(view, "#boards-there-note-cedar")
      assert has_element?(view, "a[href='/tickets/cedar--grove/gr-2']")

      again.(%{tickets: {500, %{"error" => "The disk is full."}}})
      assert has_element?(view, "#linked-board-failed-cedar--grove", "The disk is full.")
      assert has_element?(view, "a[href='/tickets/cedar--grove/gr-2']")
    end
  end

  describe "the Artifacts" do
    @describetag spec: "ontic.artifacts.project_there"

    @id "0197a000-0000-7000-8000-000000000001"

    defp own!(project, name, minutes) do
      at = DateTime.utc_now() |> DateTime.add(-minutes, :minute) |> DateTime.to_iso8601()
      props = %{"path" => "/gone/#{name}.md", "last_published_at" => at}
      made = %{kind: "artifact", name: name, props: props, domain: :work, project_id: project.id}
      {:ok, node} = Ontology.create_node(:owner, made)
      "artifact-row-n-" <> node.id
    end

    defp row(name, minutes, id \\ @id) do
      %{
        "key" => "n-" <> id,
        "name" => name,
        "at" => DateTime.add(DateTime.utc_now(), -minutes, :minute),
        "provider" => "field_note",
        "content_type" => "markdown",
        "domain" => "work",
        "thread" => %{"path" => "/chat/trees-pm", "name" => "Trees PM"}
      }
    end

    # The rows here first, then those that cedar sends.
    defp pane(conn, project) do
      view = open(conn, ~p"/projects/#{project.slug}")
      view |> element("#artifacts-toggle") |> render_click()
      render_async(view, 5_000)
      render_async(view, 5_000)
      view
    end

    defp rows(view) do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#artifacts-rows > li")
      |> LazyHTML.attribute("id")
    end

    test "are of both machines by time, and one of the other opens here", c do
      old = own!(c.project, "Old plan", 30)
      new = own!(c.project, "New plan", 1)
      second = "0197a000-0000-7000-8000-000000000002"

      cedar!(c.repo, %{
        "/peer/v1/artifacts" => fn
          %{"cursor" => "next"} -> %{"rows" => [row("Pruning", 40, second)], "next" => nil}
          _first -> %{"rows" => [row("Grafts", 10)], "next" => "next"}
        end,
        "/peer/v1/artifacts/n-#{@id}" => %{
          "row" => row("Grafts", 10),
          "preview" => %{"kind" => "markdown", "source" => "# Grafts of spring"}
        },
        "/peer/v1/artifacts/n-#{second}" => %{
          "row" => row("Pruning", 40, second),
          "preview" => %{"kind" => "html", "source" => "<h1>Pruning in autumn</h1>"}
        }
      })

      view = pane(c.conn, c.project)
      assert has_element?(view, "#artifacts-trigger", "3+")
      # The slug is the one that cedar has.
      assert_received {:asked, "/peer/v1/artifacts", %{"project" => "trees", "domain" => "work"}}
      theirs = "artifact-row-cedar--n-"
      assert rows(view) == [new, theirs <> @id, old, theirs <> second]
      assert has_element?(view, "##{theirs}#{@id}", "cedar")
      refute has_element?(view, "#artifacts-not-listed")

      view |> element("#artifact-pick-cedar--n-#{@id}") |> render_click()
      render_async(view, 5_000)
      assert has_element?(view, "#artifacts-preview", "Grafts of spring")
      assert has_element?(view, "#artifacts-preview a[href^='/instances/cedar/chat/trees-pm']")

      # A page of a thread there runs in the frame.
      view |> element("#artifact-pick-cedar--n-#{second}") |> render_click()
      render_async(view, 5_000)
      assert has_element?(view, "#artifacts-preview iframe")
    end

    test "are counted by the first page alone while nobody opens the pane", c do
      own!(c.project, "New plan", 1)

      cedar!(c.repo, %{
        "/peer/v1/artifacts" => %{"rows" => [row("Grafts", 10)], "next" => "next"}
      })

      view = open(c.conn, ~p"/projects/#{c.project.slug}")
      assert has_element?(view, "#artifacts-count", "2+")
      refute_received {:asked, "/peer/v1/artifacts", %{"cursor" => _next}}
    end

    test "of a machine that is older or away have a line that says so", c do
      mine = own!(c.project, "New plan", 1)
      cedar!(c.repo, %{}, %{"tickets" => true})
      FleetStub.older!("cedar")
      view = pane(c.conn, c.project)
      assert rows(view) == [mine]
      assert has_element?(view, "#artifacts-linked-cedar", "cedar runs an older Ontic")

      Ontic.Fleet.Store.update("cedar", &Map.put(&1, :status, :offline))
      view = pane(c.conn, c.project)
      assert has_element?(view, "#artifacts-linked-cedar", "cedar is out of reach")
    end
  end
end
