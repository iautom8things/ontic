defmodule OnticWeb.LinkedProjectAutonomyTest do
  # The autonomy settings of a project that only the linked machine annex has, read and changed
  # from here. What annex answers comes from this machine's own code, for the domains of its link.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.project.req.linked_autonomy"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, Projects, Repo}
  alias OnticWeb.LinkedAutonomy
  alias OnticWeb.Peer.ProjectController

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    {:ok, project} = Projects.create(:owner, %{name: "Harbour", domain: :work})
    autonomy = %{"slack_reply" => true, "slack_channels" => ["C0TIDES"], "cross_domain" => true}
    {:ok, project} = Projects.update_autonomy(:owner, project, autonomy)
    %{project: project}
  end

  defp annex!(project, opts \\ []) do
    domains = opts[:domains] || [:work, :personal]
    FleetStub.link!("annex", domains)
    entry = %{"slug" => project.slug, "name" => "Harbour", "domain" => "work", "lead" => nil}

    snapshot =
      Map.merge(FleetStub.snapshot(), %{
        "leads" => [entry],
        "capabilities" => Map.new(opts[:caps] || ["project_autonomy"], &{&1, true})
      })

    FleetStub.online!("annex", snapshot, fn conn ->
      conn = conn |> Plug.Conn.fetch_query_params() |> Plug.Conn.assign(:peer_domains, domains)
      conn = Plug.Conn.assign(conn, :peer_name, "annex")

      case {conn.method, String.split(conn.request_path, "/", trim: true)} do
        {"GET", ["peer", "v1", "projects", slug]} ->
          json = %{"slug" => slug, "name" => "Harbour", "domain" => "work", "workers" => []}
          Req.Test.json(conn, Map.merge(json, opts[:project] || %{}))

        {"GET", ["peer", "v1", "operator", "projects", slug, "autonomy"]} ->
          ProjectController.autonomy(conn, %{"slug" => slug})

        {"POST", ["peer", "v1", "operator", "projects", slug, "autonomy"]} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)

          ProjectController.save_autonomy(conn, Map.put(Jason.decode!(body), "slug", slug))

        _other ->
          conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => "not found"})
      end
    end)
  end

  defp there!(conn, project) do
    {:ok, view, _html} = live(conn, "/instances/annex/projects/#{project.slug}")
    settle(view)
  end

  defp settle(view) do
    for _read <- 1..4, do: render_async(view)
    view
  end

  defp turn(view, key), do: view |> element("#project-autonomy-" <> key) |> render_click()
  defp kept(project), do: Repo.reload!(project).autonomy
  defp on?(view, key), do: has_element?(view, "#project-autonomy-#{key}[aria-checked=true]")

  test "the card is the one of a project here, and a tap is saved there", c do
    annex!(c.project)
    view = there!(c.conn, c.project)
    {:ok, here, _html} = live(c.conn, "/projects/" <> c.project.slug)
    settle(here)

    for page <- [view, here] do
      assert on?(page, "slack_reply") and on?(page, "cross_domain")
      refute on?(page, "jira_edit")
      assert has_element?(page, "#project-autonomy-count", "2")
      assert has_element?(page, "#project-autonomy", "Share with personal-only machines")
      assert has_element?(page, "#project-autonomy-slack-channels[value='C0TIDES']")
    end

    turn(view, "jira_edit")
    settle(view)
    assert on?(view, "jira_edit")
    assert render(view) =~ "Saved autonomy settings."
    assert %{"jira_edit" => true, "slack_reply" => true, "cross_domain" => true} = kept(c.project)

    turn(view, "linked_messages")
    settle(view)
    assert kept(c.project)["linked_messages"]

    lists = %{"slack_channels" => "C0TIDES, C0LOCKS", "jira_projects" => "QUAY"}

    view
    |> element("#project-autonomy-allowlists")
    |> render_submit(%{"autonomy" => lists})

    settle(view)

    assert %{"slack_channels" => ["C0TIDES", "C0LOCKS"], "jira_projects" => ["QUAY"]} =
             kept(c.project)
  end

  test "one that changed there meanwhile saves nothing and shows what holds", c do
    annex!(c.project)
    view = there!(c.conn, c.project)

    {:ok, _} =
      Projects.update_autonomy(:owner, c.project, %{"slack_channels" => ["C0GATES"]})

    view
    |> element("#project-autonomy-allowlists")
    |> render_submit(%{"autonomy" => %{"slack_channels" => "C0LOCKS", "jira_projects" => ""}})

    settle(view)
    assert has_element?(view, "#project-autonomy-error", "changed on annex meanwhile")
    # What was typed stays, with what holds there under it, until it is saved.
    assert has_element?(view, "#project-autonomy-slack-channels[value='C0LOCKS']")
    assert has_element?(view, "#project-autonomy-kept-slack_channels", "On annex now: C0GATES")
    refute on?(view, "slack_reply")
    assert kept(c.project) == %{"slack_channels" => ["C0GATES"]}

    turn(view, "jira_edit")
    settle(view)
    assert has_element?(view, "#project-autonomy-slack-channels[value='C0LOCKS']")

    view |> element("#project-autonomy-allowlists") |> render_submit()
    settle(view)
    assert %{"slack_channels" => ["C0LOCKS"], "jira_edit" => true} = kept(c.project)
    refute has_element?(view, "#project-autonomy-error, #project-autonomy-kept-slack_channels")
  end

  test "over a link for work they are there to read, without a word of the other domain", c do
    annex!(c.project, domains: [:work])
    view = there!(c.conn, c.project)
    assert on?(view, "slack_reply")
    assert has_element?(view, "#project-autonomy-slack_reply[disabled]")
    assert has_element?(view, "#project-autonomy-note", "can only be changed on")
    refute has_element?(view, "#project-autonomy-save-allowlists")
    refute has_element?(view, "#project-autonomy-cross_domain, #project-autonomy-linked_messages")
    refute has_element?(view, "#project-autonomy", "personal")

    {:ok, json} = LinkedAutonomy.answer(c.project.slug, [:work], false)
    refute Jason.encode!(json) =~ ~r/cross_domain|linked_messages/

    # Nor does a request that no page sends.
    ask = &LinkedAutonomy.run(c.project.slug, %{"changes" => &1}, [:work], false)
    assert {:error, "This link" <> _} = ask.(%{"jira_edit" => %{"was" => false, "now" => true}})
    refute kept(c.project)["jira_edit"]
    {:ok, garden} = Projects.create(:owner, %{name: "Garden", domain: :personal})
    assert :none = LinkedAutonomy.answer(garden.slug, [:work], false)
    assert :none = LinkedAutonomy.run(garden.slug, %{"changes" => %{}}, [:work], true)
  end

  test "what is no setting is refused", c do
    run = &LinkedAutonomy.run(c.project.slug, &1, [:work, :personal], true)
    change = %{"was" => false, "now" => true}

    for changes <- [
          %{"made_up" => change},
          %{"jira_edit" => true},
          %{"jira_edit" => %{change | "now" => "yes"}},
          %{}
        ],
        do: assert({:error, _why} = run.(%{"changes" => changes}))

    assert {:error, _why} = run.(%{})
    refute kept(c.project)["jira_edit"]
  end

  test "an older Ontic is named", c do
    annex!(c.project, caps: ["project_edit"])
    FleetStub.older!("annex")
    view = there!(c.conn, c.project)
    assert has_element?(view, "#linked-autonomy-silent", "annex runs an older Ontic")
    refute has_element?(view, "#project-autonomy")
  end

  test "a project that is only shared has no such card", c do
    annex!(c.project, project: %{"shared" => true})
    view = there!(c.conn, c.project)
    refute has_element?(view, "#project-autonomy, #linked-autonomy-silent")
  end
end
