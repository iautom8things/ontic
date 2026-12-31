Code.require_file("../../ontic/worktrees/fixtures.exs", __DIR__)

defmodule OnticWeb.LinkedProjectWorktreesTest do
  # The Worktrees tab of a project that only the linked machine annex has. What annex answers
  # comes from this machine's own code, asked for the domains its link serves.
  use OnticWeb.ConnCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :web_pages
  @moduletag spec: "ontic.web.project.req.linked_worktrees"

  import Phoenix.LiveViewTest
  import Ontic.ToolsHelpers, only: [session!: 2]
  import Ontic.WorktreeFixtures

  alias Ontic.{FleetStub, Repo, Threads}
  alias Ontic.PrWatcher.Watch
  alias Ontic.Workers.Worker
  alias Ontic.Worktrees.Status
  alias OnticWeb.LinkedWorktrees

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    repo = repo!()
    feat = linked!(repo, "app-feat-x", "ref: refs/heads/feat/x", locked: true)
    %{repo: repo, feat: feat} |> Map.merge(project!(repo))
  end

  defp worker!(path, ref, domain) do
    {:ok, {_change, worker}} =
      Ontic.Ledger.transact({:system, :test}, "A worker for the test", fn _change ->
        {:ok,
         Repo.insert!(%Worker{
           ticket_ref: ref,
           title: "Fix the crane",
           board: "/boards/app",
           repo: "/repos/app",
           status: :started,
           worktree: path,
           domain: domain
         })}
      end)

    worker
  end

  defp annex!(project, opts \\ []) do
    test = self()
    domains = opts[:domains] || [project.domain]
    caps = opts[:caps] || ~w(project_worktrees)
    entry = %{"slug" => project.slug, "name" => "Harbour", "domain" => to_string(project.domain)}
    entry = Map.merge(entry, opts[:entry] || %{})

    snapshot =
      Map.merge(FleetStub.snapshot(), %{
        "leads" => [Map.put(entry, "lead", nil)],
        "capabilities" => Map.new(caps, &{&1, true})
      })

    its = "/peer/v1/operator/projects/#{project.slug}/worktrees"

    FleetStub.online!("annex", snapshot, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {conn.method, conn.request_path})

      case {conn.method, conn.request_path} do
        {"GET", "/peer/v1/projects/" <> _slug} ->
          Req.Test.json(conn, Map.merge(entry, %{"workers" => [], "boards" => []}))

        {"GET", ^its} ->
          sent(conn, LinkedWorktrees.answer(project.slug, domains))

        {"POST", ^its} ->
          sent(conn, LinkedWorktrees.run(project.slug, Jason.decode!(body), domains))

        _other ->
          conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => "not found"})
      end
    end)

    its
  end

  defp sent(conn, {:ok, json}), do: Req.Test.json(conn, json)

  defp sent(conn, :none),
    do: conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => "no such project"})

  defp sent(conn, {:error, why}),
    do: conn |> Plug.Conn.put_status(422) |> Req.Test.json(%{"error" => why})

  defp open!(conn, path) do
    {:ok, view, _html} = live(conn, path <> "?tab=worktrees")
    settle(view)
    view
  end

  # The project, its list, and the list again: news of that machine has the page read the project
  # anew 3 seconds later, which on a slow run replaces the read under way.
  defp settle(view), do: for(_read <- 1..4, do: render_async(view))

  defp there!(conn, project), do: open!(conn, "/instances/annex/projects/#{project.slug}")

  defp press(view, selector) do
    view |> element(selector) |> render_click()
    settle(view)
    view
  end

  # What the owner reads and can press, by row.
  defp drawn(view) do
    html = view |> element("#worktrees") |> render() |> LazyHTML.from_fragment()
    text = fn node -> node |> LazyHTML.text() |> String.split() |> Enum.join(" ") end

    {text.(html), html |> LazyHTML.query("button") |> LazyHTML.attribute("id")}
  end

  test "the tab reads as it does on that machine, and its rows open there", c do
    {:ok, thread} = Threads.create_in_worktree(c.project, c.feat, %{title: "Paint"}, by: :owner)
    worker!(c.feat, "app-1", :personal)

    Repo.insert!(%Watch{
      repo_slug: "northwind/harbour",
      pr_number: 7,
      domain: :personal,
      target_kind: :worker,
      target_ref: "app-1",
      checks_state: :failure,
      expires_at: DateTime.add(DateTime.utc_now(), 1, :day)
    })

    Ontic.TestEnv.put(Status,
      impl: Status.Stub,
      answers: %{
        c.repo => %{dirty: 0, ahead: 0, behind: 0, upstream: nil},
        c.feat => %{dirty: 3, ahead: 2, behind: 1, upstream: nil}
      }
    )

    annex!(c.project)
    view = there!(c.conn, c.project)
    assert has_element?(view, "#tab-worktrees[aria-selected=true]")
    assert has_element?(view, "#worktree-status-app-feat-x", "3 changed files, 2 ahead, 1 behind")
    assert has_element?(view, "#worktree-app-feat-x", "PR 7")

    assert has_element?(
             view,
             "#worktree-thread-#{thread.id}[href='/instances/annex/chat/#{thread.id}']"
           )

    assert has_element?(view, "#worktree-worker-app-1[href='/instances/annex/chat/app-1']")
    refute has_element?(view, "#worktree-remove-app")
    refute render(view) =~ Path.dirname(c.repo)

    assert drawn(view) == drawn(open!(c.conn, "/projects/#{c.project.slug}"))
  end

  test "New thread here and New worktree open their threads there", c do
    fake_git!()
    annex!(c.project)
    view = there!(c.conn, c.project)

    view |> form("#worktree-new", worktree: %{branch: "--force"}) |> render_submit()
    settle(view)
    assert has_element?(view, "#worktree-new-refused", "A branch name starts with")

    view |> form("#worktree-new", worktree: %{branch: "feat/new"}) |> render_submit()
    settle(view)

    [thread] =
      Enum.filter(Threads.list_for_project(c.project), &(&1.worktree_branch == "feat/new"))

    assert has_element?(view, "#worktree-pending-#{thread.id}", "Setting up")

    # That machine does not tell this page, which asks again by itself.
    failed =
      "Ontic could not make #{Path.dirname(c.repo)}/app-feat-new. /opt/far away/x said: " <>
        "no '/opt/far away/tools', PATH=/opt/far/bin:~/.far/lib, see https://example.com/a/b"

    {:ok, _} = Threads.worktree_made(thread, {:error, failed})
    send(view.pid, {:read_linked_worktrees, "annex", :soon})
    settle(view)
    assert has_element?(view, "#worktree-failed-#{thread.id}", "could not make app-feat-new.")
    words = view |> element("#worktree-failed-#{thread.id}") |> render()
    assert words =~ "PATH=bin:lib, see https://example.com/a/b"
    assert words =~ "tools"
    refute words =~ "/opt"
    refute has_element?(view, "#worktree-failed-#{thread.id}-diagnose")
    press(view, "#worktree-archive-#{thread.id}")
    refute has_element?(view, "#worktree-failed-#{thread.id}")
    assert %{archived_at: %DateTime{}} = Threads.get(thread.id)

    view |> element("#worktree-new-thread-app-feat-x") |> render_click()
    {"/instances/annex/chat/" <> id, _flash} = assert_redirect(view)
    assert %{worktree: path, worktree_state: :ready} = Threads.get(id)
    assert path == c.feat
  end

  test "Remove loses changes only after git kept the worktree, and ends a session first", c do
    log = fake_git!(1)
    annex!(c.project)
    view = c.conn |> there!(c.project) |> press("#worktree-remove-app-feat-x")
    assert has_element?(view, "#worktree-refused-app-feat-x", "Git kept the worktree.")
    assert git_calls(log) == ["worktree remove #{c.feat}"]

    log = fake_git!()
    press(view, "#worktree-force-app-feat-x")
    assert git_calls(log) == ["worktree remove --force #{c.feat}"]
    refute has_element?(view, "#worktree-refused-app-feat-x")

    busy = linked!(c.repo, "app-busy", "ref: refs/heads/busy")
    session = session!(c.pm, %{cwd: busy, status: :idle})
    view = c.conn |> there!(c.project) |> press("#worktree-remove-app-busy")
    assert %{status: :ended, end_reason: :ended_by_owner} = Repo.reload!(session)
    assert List.last(git_calls(log)) == "worktree remove #{busy}"
    assert render(view) =~ "Removed the worktree app-busy. Its branch stays."
  end

  test "a link for one domain gets nothing of the other one", c do
    log = fake_git!()
    worker!(c.feat, "app-1", nil)
    own = session!(c.pm, %{cwd: c.feat, status: :idle})
    only = [:personal]
    slug = c.project.slug
    find = fn {:ok, json} -> Enum.find(json["worktrees"], &(&1["name"] == "app-feat-x")) end

    assert %{"workers" => [], "live" => true, "removable" => true} =
             find.(LinkedWorktrees.answer(slug, only))

    assert %{"workers" => [%{"ref" => "app-1"}]} =
             find.(LinkedWorktrees.answer(slug, [:work, :personal]))

    assert LinkedWorktrees.answer(slug, [:work]) == :none
    assert LinkedWorktrees.run(slug, %{"act" => "new", "id" => "x"}, [:work]) == :none

    # A work session in the same folder: this link cannot end it, and reads no word about it.
    other = project!(repo!("other"), domain: :work)
    hidden = session!(other.pm, %{cwd: c.feat, status: :idle})
    Repo.update!(Ecto.Changeset.change(own, status: :ended))

    assert %{"live" => false, "removable" => false, "id" => id} =
             find.(LinkedWorktrees.answer(slug, only))

    remove = %{"act" => "remove", "id" => id, "end" => true}

    assert {:error, "That worktree can only be removed on its own machine."} =
             LinkedWorktrees.run(slug, remove, only)

    assert Repo.reload!(hidden).status == :idle
    assert git_calls(log) == []
    assert {:error, _gone} = LinkedWorktrees.run(slug, %{remove | "id" => c.feat}, only)
  end

  test "a thread on a login the link may not use is not made, and the page says what to do", c do
    annex!(c.project)
    view = there!(c.conn, c.project)
    {:ok, _pm} = Ontic.Agents.update(:owner, c.pm, %{profile: "work"}, c.pm.version)
    before = length(Threads.list_for_project(c.project))

    view |> form("#worktree-new", worktree: %{branch: "feat/new"}) |> render_submit()
    settle(view)
    said = view |> element("#worktree-new-refused") |> render()
    assert said =~ "starts its threads with a login that this link may not use"
    refute said =~ "Name a"
    assert length(Threads.list_for_project(c.project)) == before
  end

  test "what that machine does not show any more leaves the tab", c do
    annex!(c.project)
    view = there!(c.conn, c.project)
    assert has_element?(view, "#worktree-app-feat-x")

    # Out of reach, it keeps what it knew.
    online = Ontic.Fleet.Store.get("annex")
    Ontic.Fleet.Store.update("annex", &Map.put(&1, :status, :offline))
    send(view.pid, {:read_linked_worktrees, "annex", :soon})
    settle(view)
    assert has_element?(view, "#worktree-app-feat-x")
    assert has_element?(view, "#linked-worktrees-silent", "annex is out of reach")
    Ontic.Fleet.Store.update("annex", fn _away -> online end)

    # The project went to a domain that the link does not serve.
    {:ok, _project} = Ontic.Projects.update(:owner, c.project, %{domain: :work})
    send(view.pid, {:read_linked_worktrees, "annex", :soon})
    settle(view)
    refute has_element?(view, "#worktree-app-feat-x")
    assert has_element?(view, "#linked-worktrees-silent", "no such project")
  end

  test "news of a busy machine does not have it look through its worktrees each time", c do
    its = annex!(c.project)
    view = there!(c.conn, c.project)
    assert_received {"GET", ^its}

    for _news <- 1..3 do
      send(view.pid, :read_linked_project)
      settle(view)
    end

    assert_received {"GET", "/peer/v1/projects/" <> _slug}
    refute_received {"GET", ^its}

    # Its 15 seconds are over, and it is asked once for all three.
    send(view.pid, {:read_linked_worktrees, "annex", :later})
    settle(view)
    assert_received {"GET", ^its}
    refute_received {"GET", ^its}
  end

  test "an older Ontic is named", c do
    its = annex!(c.project, caps: [])
    FleetStub.older!("annex")
    view = there!(c.conn, c.project)

    assert has_element?(
             view,
             "#linked-worktrees-silent",
             "annex runs an older Ontic, so its worktrees are not shown. Update it there."
           )

    refute has_element?(view, "#worktrees")
    refute_received {"GET", ^its}
  end

  test "a project that is only shared has no such tab", c do
    its = annex!(c.project, entry: %{"shared" => true})
    view = there!(c.conn, c.project)
    refute has_element?(view, "#tab-worktrees")
    refute_received {"GET", ^its}
  end
end
