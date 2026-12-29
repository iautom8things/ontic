Code.require_file("../../ontic/workers/helpers.exs", __DIR__)

defmodule OnticWeb.RailOpenTreesTest do
  # The branches a browser keeps unfolded come with the connect, so a page that opens by
  # navigating never draws them folded first (ontic.web.shell.req.rail_trees).
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Ontic.WorkersHelpers, only: [insert_worker!: 1, worker_session!: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Projects, ToolsHelpers}

  setup :register_and_log_in_owner

  setup do
    s = ToolsHelpers.seed!()
    slug = "harbor-#{System.unique_integer([:positive])}"
    {:ok, project} = Projects.create(:owner, %{name: slug, slug: slug, domain: :work})
    version = Agents.current_version(s.chief)

    {:ok, %{agent: pm}} =
      Agents.create(:owner, %{
        slug: slug <> "-pm",
        name: slug <> " PM",
        kind: :chat,
        project_id: project.id,
        harness: version.harness,
        model: version.model,
        profile: version.profile,
        permission: version.permission,
        tools: version.tools
      })

    {:ok, project} = Projects.update(:owner, project, %{lead_agent_id: pm.id})
    session = ToolsHelpers.session!(pm, %{project_id: project.id})
    ref = slug <> "-w1"

    insert_worker!(%{
      ticket_ref: ref,
      board: "b",
      repo: "/tmp/b",
      status: :started,
      project_id: project.id,
      started_by_agent_id: pm.id,
      started_by_session_id: session.id
    })

    worker_session!(ref, %{project_id: project.id})
    %{fold: "#tree-fold-thread-row-" <> pm.slug, child: "#rail #thread-row-" <> ref, pm: pm}
  end

  defp kept(view) do
    [keys] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#rail-trees")
      |> LazyHTML.attribute("data-unfolded")

    Jason.decode!(keys)
  end

  @tag spec: "ontic.web.shell.req.rail_trees"
  test "the first connected render draws the branches the browser kept", c do
    {:ok, view, _html} = live(c.conn, "/workers")
    refute has_element?(view, c.child)
    assert kept(view) == []

    view |> element(c.fold) |> render_click()
    assert has_element?(view, c.child)
    assert [key] = kept(view)

    conn = put_connect_params(c.conn, %{"open_trees" => [key]})

    for path <- ["/workers", "/usage", "/chat/" <> c.pm.slug] do
      {:ok, view, html} = live(conn, path)
      drawn = LazyHTML.from_fragment(html)
      assert [_row] = drawn |> LazyHTML.query(c.child) |> Enum.to_list()
      assert ["true"] = drawn |> LazyHTML.query(c.fold) |> LazyHTML.attribute("aria-expanded")
      # Where the page looks before it tells the server which keys are missing.
      assert kept(view) == [key]

      view |> element(c.fold) |> render_click()
      refute has_element?(view, c.child)
      assert kept(view) == []
    end
  end

  @tag spec: "ontic.web.shell.req.rail_trees"
  test "what a browser should not send opens nothing", c do
    for sent <- ["chat:x", %{"0" => "chat:x"}, [1, nil, %{}], [String.duplicate("x", 129)], nil] do
      {:ok, view, _html} =
        c.conn |> put_connect_params(%{"open_trees" => sent}) |> live("/workers")

      assert kept(view) == []
      refute has_element?(view, c.child)
    end
  end
end
