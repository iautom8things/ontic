Code.require_file("../../ontic/worktrees/fixtures.exs", __DIR__)

defmodule OnticWeb.WorktreesThereTest do
  # The Worktrees tab of a project that annex has too. This machine's own code answers for annex,
  # so both sections have the same worktrees and only their ids and taps tell them apart.
  use OnticWeb.ConnCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :web_pages
  @moduletag spec: "ontic.web.project.req.worktrees_there"

  import Phoenix.LiveViewTest
  import Ontic.WorktreeFixtures

  alias Ontic.{FleetStub, Projects, Threads}
  alias OnticWeb.LinkedWorktrees

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    repo = repo!()
    feat = linked!(repo, "app-feat-x", "ref: refs/heads/feat/x")
    %{project: project} = project!(repo)
    key = "northwind/harbour-#{System.unique_integer([:positive])}"
    {:ok, project} = Projects.update(:owner, project, %{repo_key: key})
    %{project: project, feat: feat}
  end

  defp annex!(project, entry \\ %{}, caps \\ %{"project_worktrees" => true}) do
    test = self()
    domain = to_string(project.domain)
    has = %{"slug" => "quay", "name" => "Quay", "domain" => domain, "repo" => project.repo_key}
    leads = [has |> Map.put("lead", nil) |> Map.merge(entry)]
    snapshot = Map.merge(FleetStub.snapshot(), %{"leads" => leads, "capabilities" => caps})

    FleetStub.online!("annex", snapshot, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {conn.method, conn.request_path, self()})
      if caps["held"], do: receive(do: (:go -> :ok))

      answer =
        case {conn.method, conn.request_path} do
          {"GET", "/peer/v1/operator/projects/quay/worktrees"} ->
            LinkedWorktrees.answer(project.slug, [project.domain])

          {"POST", "/peer/v1/operator/projects/quay/worktrees"} ->
            LinkedWorktrees.run(project.slug, Jason.decode!(body), [project.domain])

          _other ->
            :none
        end

      case answer do
        {:ok, json} -> Req.Test.json(conn, json)
        {:error, why} -> conn |> Plug.Conn.put_status(422) |> Req.Test.json(%{"error" => why})
        :none -> conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => "No."})
      end
    end)
  end

  defp open(conn, project) do
    {:ok, view, _html} = live(conn, ~p"/projects/#{project.slug}?tab=worktrees")
    for _read <- 1..3, do: render_async(view, 5_000)
    view
  end

  test "has the worktrees of both, each under its machine", c do
    annex!(c.project)
    view = open(c.conn, c.project)
    refute has_element?(view, "#project-worktrees-not-listed")
    assert has_element?(view, "#worktrees #worktree-app-feat-x", "feat/x")
    assert has_element?(view, "#worktrees-there-annex-h", "annex")
    assert has_element?(view, "#worktrees-there-annex #annex--worktree-app-feat-x", "feat/x")

    ids =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[id]")
      |> LazyHTML.attribute("id")

    assert ids -- Enum.uniq(ids) == []
  end

  test "a tap goes to the machine it stands under, and the other form keeps still", c do
    annex!(c.project)
    view = open(c.conn, c.project)
    form = element(view, "#annex--worktree-new")
    render_change(form, %{"worktree" => %{"branch" => "feat/far"}})
    assert has_element?(view, "#annex--worktree_branch[value='feat/far']")
    refute has_element?(view, "#worktree_branch[value='feat/far']")
    refute_received {"POST", _nothing_yet, _pid}

    view |> element("#annex--worktree-new-thread-app-feat-x") |> render_click()
    {path, _flash} = assert_redirect(view, 5_000)
    assert "/instances/annex/chat/" <> id = path
    assert Threads.get(id)
    assert_received {"POST", "/peer/v1/operator/projects/quay/worktrees", _pid}
  end

  test "what that machine says of a tap stands on the page", c do
    annex!(c.project)
    view = open(c.conn, c.project)
    File.rm_rf!(c.feat)
    view |> element("#annex--worktree-remove-app-feat-x") |> render_click()
    render_async(view, 5_000)
    # Either git put it away or it says why not, and both are on the page.
    assert has_element?(view, "#toasts", "worktree") or
             has_element?(view, "#annex--worktree-refused-app-feat-x")
  end

  test "one question is out at a time, and news asks again only after a while", c do
    annex!(c.project, %{}, %{"project_worktrees" => true, "held" => true})
    {:ok, view, _html} = live(c.conn, ~p"/projects/#{c.project.slug}?tab=worktrees")
    assert_receive {"GET", _path, first}, 5_000
    send(view.pid, :fleet_refreshed)
    send(view.pid, {:read_linked_worktrees, "annex", :soon})
    render(view)
    refute_receive {"GET", _path, _pid}, 200

    # What was asked for meanwhile goes out once the answer is here.
    send(first, :go)
    assert_receive {"GET", _path, second}, 5_000
    send(second, :go)
    render_async(view, 5_000)
    assert has_element?(view, "#annex--worktree-app-feat-x")

    send(view.pid, :fleet_refreshed)
    render(view)
    refute_receive {"GET", _path, _pid}, 200
  end

  test "an older or absent machine has a line, and one that only shares it nothing", c do
    annex!(c.project, %{}, %{})
    FleetStub.older!("annex")
    assert has_element?(open(c.conn, c.project), "#annex--linked-worktrees-silent", "annex")

    Ontic.Fleet.Store.update(
      "annex",
      &put_in(&1.snapshot["leads"], [Map.put(hd(&1.snapshot["leads"]), "shared", true)])
    )

    refute has_element?(open(c.conn, c.project), "#worktrees-there-annex")
  end
end
