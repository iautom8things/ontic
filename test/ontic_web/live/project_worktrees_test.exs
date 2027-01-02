Code.require_file("../../ontic/worktrees/fixtures.exs", __DIR__)

defmodule OnticWeb.ProjectWorktreesTest do
  # DEV2 (ontic.worktrees.project_tab): the project's Worktrees tab, the
  # worktree badge and Cmd K's worktree matches. Git is a logging fake and
  # status comes from the stub, so the page forks nothing real.
  use OnticWeb.ConnCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :web_pages

  import Phoenix.LiveViewTest
  import Ontic.ToolsHelpers, only: [session!: 2]
  import Ontic.WorktreeFixtures

  alias Ontic.{Repo, Threads}
  alias Ontic.Jobs.WorktreeCreate
  alias Ontic.Workers.Worker
  alias Ontic.Worktrees.Status
  alias OnticWeb.WorktreeComponents

  setup :register_and_log_in_owner

  setup do
    repo = repo!()
    feat = linked!(repo, "app-feat-x", "ref: refs/heads/feat/x", locked: true)
    loose = linked!(repo, "app-loose", "0123456789abcdef0123456789abcdef01234567")
    %{repo: repo, feat: feat, loose: loose} |> Map.merge(project!(repo))
  end

  defp worker!(path) do
    {:ok, {_change, worker}} =
      Ontic.Ledger.transact({:system, :test}, "A worker for the test", fn _change ->
        {:ok,
         Repo.insert!(%Worker{
           ticket_ref: "app-1",
           title: "Fix the login",
           board: "/boards/app",
           repo: "/repos/app",
           status: :started,
           worktree: path,
           domain: :personal
         })}
      end)

    worker
  end

  defp tab(conn, project) do
    {:ok, view, _html} = live(conn, "/projects/#{project.slug}?tab=worktrees")
    # Drain :load_tab -> :wt_inventory -> :wt_status
    render_async(view)
    render_async(view)
    render_async(view)
    view
  end

  @tag spec: ["ontic.worktrees.project_tab", "ontic.worktrees.domain_isolation"]
  test "the tab of a work project finds its repo without a remote", %{conn: conn, repo: repo} do
    %{project: work} = project!(repo, domain: :work)
    assert conn |> tab(work) |> has_element?("#worktrees-no-repo")

    work_folder!(repo)
    view = tab(conn, work)
    refute has_element?(view, "#worktrees-no-repo")
    assert render(view) =~ "app-feat-x"
  end

  @tag spec: [
         "ontic.worktrees.project_tab",
         "ontic.worktrees.status",
         "ontic.worktrees.thread_binding",
         "ontic.worktrees.badge",
         "ontic.worktrees.search"
       ]
  test "lists worktrees with status, binds New thread here, renders badge, and matches in Cmd K",
       ctx do
    %{conn: conn, project: project, repo: repo, feat: feat} = ctx
    {:ok, thread} = Threads.create_in_worktree(project, feat, %{title: "Login fix"}, by: :owner)
    worker!(feat)

    Ontic.TestEnv.put(Status,
      impl: Status.Stub,
      answers: %{
        repo => %{dirty: 0, ahead: 0, behind: 0, upstream: "origin/main"},
        feat => %{dirty: 3, ahead: 2, behind: 1, upstream: "origin/feat/x"}
      }
    )

    view = tab(conn, project)

    assert has_element?(view, "#tab-worktrees[aria-selected=true]")
    assert has_element?(view, "#worktree-app [data-lamp]", "Main checkout")
    assert has_element?(view, "#worktree-status-app", "No changes")
    refute has_element?(view, "#worktree-remove-app")

    assert has_element?(view, "#worktree-name-app-feat-x", "feat/x")
    assert has_element?(view, "#worktree-locked-app-feat-x")
    assert has_element?(view, "#worktree-status-app-feat-x", "3 changed files, 2 ahead, 1 behind")
    assert has_element?(view, "#worktree-thread-#{thread.id}", "Login fix")
    assert has_element?(view, "#worktree-worker-app-1", "Fix the login")

    assert has_element?(view, "#worktree-name-app-loose", "0123456")
    assert has_element?(view, "#worktree-detached-app-loose")
    assert has_element?(view, "#worktree-new-thread-app-feat-x")
    assert has_element?(view, "#worktree-new-thread-app")
    assert has_element?(view, "#worktree-new-thread-app-loose")

    assert {:error, {:live_redirect, %{to: "/chat/" <> bound_id}}} =
             view |> element("#worktree-new-thread-app-feat-x") |> render_click()

    assert %{worktree: ^feat, worktree_state: :ready} = Threads.get(bound_id)

    html = render_component(&WorktreeComponents.badge/1, name: "feat/x", id: "b")
    assert html =~ ~s(data-worktree="feat/x")

    {:ok, overview, _html} = live(conn, "/projects/#{project.slug}")
    overview |> form("#palette-form", %{"q" => "feat/x"}) |> render_change()
    render_async(overview)

    assert has_element?(
             overview,
             ~s(#palette [data-palette-row] a[href="/chat/#{thread.id}"] [data-worktree="feat/x"])
           )

    overview |> form("#palette-form", %{"q" => "app-feat-x"}) |> render_change()
    render_async(overview)

    assert has_element?(
             overview,
             ~s(#palette [data-palette-row] a[href="/chat/app-1"] [data-worktree="app-1"])
           )

    refute has_element?(overview, ~s(#palette [data-worktree="app-feat-x"]))
  end

  @tag spec: ["ontic.worktrees.project_tab", "ontic.worktrees.async_create"]
  test "New worktree refuses bad names, creates async off-page, and failed setups show Diagnose and Archive",
       ctx do
    %{conn: conn, project: project, repo: repo} = ctx
    fake_git!()
    view = tab(conn, project)

    view |> form("#worktree-new", worktree: %{branch: "--force"}) |> render_submit()
    assert has_element?(view, "#worktree-new-refused", "A branch name starts with")
    refute_enqueued(worker: WorktreeCreate)

    view |> form("#worktree-new", worktree: %{branch: "feat/new"}) |> render_submit()
    [thread] = Enum.filter(Threads.list_for_project(project), &(&1.worktree_branch == "feat/new"))
    assert has_element?(view, "#worktree-pending-#{thread.id}", "Setting up")

    perform_job(WorktreeCreate, %{
      thread_id: thread.id,
      repo: repo,
      branch: "feat/new"
    })

    render_async(view)
    refute has_element?(view, "#worktree-pending-#{thread.id}")
    assert has_element?(view, "#worktree-app-feat-new #worktree-thread-#{thread.id}")

    {:ok, failed} =
      Threads.create_in_worktree(project, {:new, "feat/bad"}, %{}, by: :owner)

    {:ok, _} = Threads.worktree_made(failed, {:error, "Ontic could not make the worktree."})
    failed_view = tab(conn, project)

    assert has_element?(
             failed_view,
             "#worktree-failed-#{failed.id}",
             "Ontic could not make the worktree."
           )

    assert has_element?(failed_view, "#worktree-failed-#{failed.id}-diagnose")
    failed_view |> element("#worktree-archive-#{failed.id}") |> render_click()
    refute has_element?(failed_view, "#worktree-pending-#{failed.id}")
    assert %{archived_at: %DateTime{}} = Threads.get(failed.id)
  end

  @tag spec: ["ontic.worktrees.project_tab", "ontic.worktrees.safe_remove"]
  test "Remove asks git without force, and offers the irreversible force only after git keeps it",
       ctx do
    %{conn: conn, project: project, feat: feat} = ctx
    log = fake_git!(1)
    view = tab(conn, project)

    view |> element("#worktree-remove-app-feat-x") |> render_click()
    assert has_element?(view, "#worktree-refused-app-feat-x", "Git kept the worktree.")
    assert git_calls(log) == ["worktree remove #{feat}"]

    log = fake_git!()

    view
    |> element("#worktree-force-app-feat-x[data-intent=irreversible]")
    |> render_click()

    assert git_calls(log) == ["worktree remove --force #{feat}"]
    refute has_element?(view, "#worktree-refused-app-feat-x")

    linked!(ctx.repo, "app-busy", "ref: refs/heads/busy")
    busy = Path.join(Path.dirname(ctx.repo), "app-busy")
    session = session!(ctx.pm, %{cwd: busy, status: :idle})
    view = tab(conn, project)

    view
    |> element("#worktree-remove-app-busy", "End session and remove")
    |> render_click()

    assert %{status: :ended, end_reason: :ended_by_owner} = Repo.reload!(session)
    assert List.last(git_calls(log)) == "worktree remove #{busy}"

    assert {:cont, _} =
             OnticWeb.ProjectLive.Worktrees.handle_event("other", %{}, %Phoenix.LiveView.Socket{})
  end
end
