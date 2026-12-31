Code.require_file("../../ontic/worktrees/fixtures.exs", __DIR__)

defmodule OnticWeb.DiffDrawerTest do
  # DEV3 (ontic.git_diff): the thread header's Diff drawer over the diff
  # stub, so nothing forks git. Its one boundary test with real git is
  # test/ontic/worktrees/diff_git_test.exs.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.WorktreeFixtures

  alias Ontic.{Ledger, Repo, Threads}
  alias Ontic.Workers.Worker
  alias Ontic.Worktrees.Diff
  alias OnticWeb.{DiffComponents, DiffDrawer}
  alias OnticWeb.ThreadComponents
  alias OnticWeb.ThreadLive.{RemoteActivity, Thread}

  @a_ex """
  diff --git a/lib/a.ex b/lib/a.ex
  --- a/lib/a.ex
  +++ b/lib/a.ex
  @@ -1,3 +1,4 @@ defmodule A
   keep
  -old
  +new ghp_live
  +more
  """

  setup :register_and_log_in_owner

  setup do
    repo = repo!()
    feat = linked!(repo, "app-feat-x", "ref: refs/heads/feat/x")
    %{project: project} = project!(repo)
    made!(project, feat)
    {:ok, thread} = Threads.create_in_worktree(project, feat, %{title: "Login fix"}, by: :owner)

    Ontic.TestEnv.put(Diff,
      impl: Diff.Stub,
      notify: self(),
      answers: %{
        feat => %{
          uncommitted: [
            %{path: "lib/a.ex", added: 2, deleted: 1},
            %{path: ".env", added: 1, deleted: 1},
            %{path: "logo.png", hold: :binary}
          ],
          branch: [%{path: "lib/c.ex", status: :added, added: 1, deleted: 0}],
          patches: %{"lib/a.ex" => @a_ex}
        }
      }
    )

    %{thread: thread, feat: feat, project: project}
  end

  defp worker!(attrs) do
    {:ok, {_change, worker}} =
      Ledger.transact({:system, :test}, "A worker for the test", fn _change ->
        {:ok,
         Repo.insert!(
           struct(
             %Worker{
               ticket_ref: "dev3-#{System.unique_integer([:positive])}",
               title: "Fix the login",
               board: "/boards/app",
               repo: "/repos/app",
               status: :started,
               domain: :personal
             },
             attrs
           )
         )}
      end)

    worker
  end

  defp open!(conn, thread) do
    {:ok, view, _html} = live(conn, "/chat/#{thread.id}")
    view |> element("#diff-drawer-toggle") |> render_click()
    render_async(view)
    view
  end

  @tag spec: "ontic.git_diff.on_demand"
  test "only a ready bound thread or local worker has the drawer, closed reads nothing, and phone opens from More",
       ctx do
    assert DiffDrawer.available?(%{record: ctx.thread})
    refute DiffDrawer.available?(%{record: %{ctx.thread | worktree_state: :pending}})
    refute DiffDrawer.available?(%{record: %{worktree: "/tmp/wt", worktree_branch: "feat/demo"}})
    refute DiffDrawer.available?(%{kind: :chat, record: nil})
    refute DiffDrawer.available?(nil)

    local = worker!(%{worktree: ctx.feat})
    removed = worker!(%{worktree: ctx.feat, worktree_removed_at: DateTime.utc_now()})

    assert DiffDrawer.available?(%{kind: :worker, ref: local.ticket_ref})
    refute DiffDrawer.available?(%{kind: :worker, ref: removed.ticket_ref})

    {:ok, view, _html} = live(ctx.conn, "/chat/#{ctx.thread.id}")
    assert has_element?(view, "#thread-more #diff-drawer-toggle[aria-expanded=false]")
    refute has_element?(view, "#diff-sheet")
    refute_received {:diff_stub, _call, _root}

    closed = render_component(DiffDrawer, id: "diff-drawer", thread: %{record: ctx.thread})
    button = OnticWeb.DrawerToggle.render(%{id: "diff-trigger", open: false})
    assert byte_size(closed) + IO.iodata_length(Phoenix.HTML.Safe.to_iodata(button)) < 1_024

    # More is the phone's one way there, and the diff fills its screen.
    view |> element("#thread-more #diff-drawer-toggle") |> render_click()
    assert has_element?(view, "#page-overlays #diff-sheet[data-detents=full]")
    refute has_element?(view, "#main #diff-sheet")

    {:ok, home, _html} = live(ctx.conn, "/")
    refute has_element?(home, "#diff-drawer-toggle")
  end

  @tag spec: "ontic.git_diff.drawer"
  test "beside Last turn, the branch label drops only the origin prefix" do
    assert %{label: "Branch vs main", tooltip: "Branch vs origin/main"} =
             DiffDrawer.branch_option("origin/main", true)

    assert %{label: "Branch vs upstream/main"} = DiffDrawer.branch_option("upstream/main", true)
    assert %{label: "Branch"} = DiffDrawer.branch_option(nil, true)
  end

  @tag spec: ["ontic.git_diff.drawer", "ontic.git_diff.scopes", "ontic.git_diff.secret_safety"]
  test "open, it lists files, holds secrets and binaries, switches scope, and closes on thread move",
       ctx do
    {:ok, other} =
      Threads.create_in_worktree(ctx.project, ctx.feat, %{title: "Other"}, by: :owner)

    view = open!(ctx.conn, ctx.thread)

    assert_received {:diff_stub, :list, _root}
    assert has_element?(view, "#diff-drawer-toggle[aria-expanded=true]")
    assert has_element?(view, "#diff-sheet.o-inspector[role=dialog]")
    assert has_element?(view, "#thread[data-diff-beside]")
    assert has_element?(view, "#diff-file-0[aria-expanded=false]", "lib/a.ex")
    assert has_element?(view, "#diff-file-0", "+2")

    # .env is held as a secret, so its lines stay out of the total.
    assert has_element?(view, "#diff-total", "3 files")
    assert has_element?(view, "#diff-total", "+2")
    assert has_element?(view, "#diff-total", "-1")

    assert has_element?(
             view,
             "#diff-file-1[data-hold=secret]",
             DiffComponents.hold_words(:secret)
           )

    assert has_element?(
             view,
             "#diff-file-2[data-hold=binary]",
             DiffComponents.hold_words(:binary)
           )

    assert DiffComponents.hold_words(:secret) == "Hidden (may hold secrets)"
    assert has_element?(view, "#diff-file-0", DiffComponents.status_word(:modified))
    refute has_element?(view, "#diff-file-1 button")

    view |> element("#diff-wide") |> render_click()
    assert has_element?(view, "#diff-sheet.o-panel-wide:not(.o-inspector)")
    refute has_element?(view, "#thread[data-diff-beside]")
    view |> element("#diff-wide") |> render_click()
    assert has_element?(view, "#thread[data-diff-beside]")

    view |> element("#diff-scope-branch") |> render_click()
    render_async(view)
    assert has_element?(view, "#diff-scope-branch", "Branch vs origin/main")
    assert has_element?(view, "#diff-base", "origin/main as last fetched")
    assert has_element?(view, "#diff-file-0", "lib/c.ex")

    render_patch(view, "/chat/#{other.id}")
    assert has_element?(view, "#diff-drawer-toggle[aria-expanded=false]")
    refute has_element?(view, "#diff-sheet")
    refute has_element?(view, "#thread[data-diff-beside]")
  end

  @tag spec: ["ontic.web.threads.req.panel_tabs", "ontic.git_diff.drawer"]
  test "the diff is a tab of Logs, keeps what is open in it, and closes with Logs", ctx do
    view = open!(ctx.conn, ctx.thread)
    press = fn id -> view |> element(id) |> render_click() end

    assert has_element?(view, ".o-panel-bar[data-covers] #panel-tabs-logs[aria-checked=true]")
    assert has_element?(view, "#diff-tabs-diff[aria-checked=true]")
    press.("#diff-file-0")
    render_async(view)
    assert has_element?(view, "#diff-file-0[aria-expanded=true]")

    press.("#diff-tabs-usage")
    assert has_element?(view, "#thread-inspector #inspector-tabs-usage[aria-checked=true]")
    assert has_element?(view, "#diff-sheet[data-under]")

    press.("#inspector-tabs-diff")
    refute has_element?(view, "#thread-inspector")
    assert has_element?(view, "#diff-sheet:not([data-under]) #diff-file-0[aria-expanded=true]")

    # In full screen there are no tabs, and it comes back to its place.
    press.("#diff-wide")
    refute has_element?(view, "#diff-tabs")
    refute has_element?(view, ".o-panel-bar[data-covers]")
    press.("#diff-wide")

    press.("#diff-tabs-context")
    press.("#inspector-close")
    refute has_element?(view, "#thread-inspector")
    refute has_element?(view, "#diff-sheet")

    # The shortcut leads from another tab to the diff.
    press.("#inspector-toggle")
    render_hook(view, "toggle_diff", %{})
    assert has_element?(view, "#diff-sheet:not([data-under])")
    refute has_element?(view, "#thread-inspector")
    press.("#panel-tabs-work")
    refute has_element?(view, "#diff-sheet")
    assert has_element?(view, "#thread-workbench[data-state=open]:not([data-under])")
  end

  @tag spec: ["ontic.git_diff.comment_chip", "ontic.git_diff.secret_safety"]
  @tag :capture_log
  test "a picked span screens secrets, fails closed on scan error with retry, and adds a diff chip",
       ctx do
    Ontic.TestEnv.put(Ontic.Secrets, impl: Ontic.FoundSecrets)
    view = open!(ctx.conn, ctx.thread)

    view |> element("#diff-file-0") |> render_click()
    render_async(view)

    assert has_element?(view, "#diff-file-0[aria-expanded=true]")
    assert has_element?(view, "#diff-lines-0-2[data-kind=del]", "old")
    assert has_element?(view, "#diff-lines-0-3[data-kind=add]", "[redacted]")
    refute render(view) =~ "ghp_"

    view |> element("#diff-lines-0-1") |> render_click()
    render_async(view)
    view |> element("#diff-lines-0-3") |> render_click()
    render_async(view)
    assert has_element?(view, "#diff-lines-0-2[aria-current=true]")
    assert has_element?(view, "#diff-pick", "lib/a.ex:1-2")

    assert view |> element("#diff-comment-send") |> render() =~ "ontic:snap"
    refute view |> element("#diff-comment-send") |> render() =~ "ghp_"
    view |> element("#diff-comment") |> render_click()
    assert has_element?(view, "[id^='chip-diff_line-']", "lib/a.ex:1-2")
    assert has_element?(view, "#diff-open-0", "Added to your message.")
    refute has_element?(view, "#diff-pick")

    # Secret screen failure refuses adding a chip until retry succeeds.
    Ontic.TestEnv.put(Ontic.Secrets, impl: Ontic.UnfinishedSecrets)
    view |> element("#diff-lines-0-2") |> render_click()
    render_async(view)
    assert has_element?(view, "#diff-pick-failed", "could not check")
    assert has_element?(view, "#diff-pick-retry")
    refute has_element?(view, "#diff-comment")

    Ontic.TestEnv.put(Ontic.Secrets, impl: Ontic.Secrets.Clean)
    view |> element("#diff-pick-retry") |> render_click()
    render_async(view)
    assert has_element?(view, "#diff-comment")
  end

  @tag spec: "ontic.web.threads.req.session_info_in_view"
  test "session_info shows the bound worktree badge when a thread has a worktree" do
    thread = %Thread{
      kind: :chat,
      slug: "demo-thread",
      name: "Demo thread",
      record: %{
        id: Ecto.UUID.generate(),
        worktree: "/tmp/wt-demo",
        worktree_branch: "feat/demo",
        effort: nil,
        pinned_at: nil,
        archived_at: nil
      },
      version: %{
        id: "v-1",
        agent_id: Ecto.UUID.generate(),
        skills: [],
        harness: :claude,
        model: "claude-sonnet-4-6",
        profile: "personal",
        permission: :ask,
        config: %{}
      },
      runs: %{harness: :claude, model: "claude-sonnet-4-6", profile: "personal", effort: nil}
    }

    html =
      render_component(&ThreadComponents.session_info/1,
        thread: thread,
        session: nil,
        presence: :off,
        mode: :ask,
        pairs: [],
        watches: []
      )

    doc = LazyHTML.from_fragment(html)
    assert Enum.count(LazyHTML.query(doc, "#session-info-worktree")) == 1
    assert doc |> LazyHTML.query("#session-info-worktree") |> LazyHTML.text() =~ "feat/demo"
  end

  test "unlocks DiffDrawer for any local git repo thread cwd or subdirectory", ctx do
    sub = Path.join(ctx.feat, "lib/nested")
    File.mkdir_p!(sub)
    non_git = Ontic.TestTmp.dir!("non-git-folder")

    assert DiffDrawer.available?(%{kind: :chat, cwd: ctx.feat})
    assert DiffDrawer.available?(%{kind: :chat, cwd: sub})
    assert DiffDrawer.available?(%{kind: :chat}, %{cwd: sub})
    refute DiffDrawer.available?(%{kind: :chat, cwd: non_git})
    assert DiffDrawer.git_root(sub) == Path.expand(ctx.feat)
    assert DiffDrawer.git_root(non_git) == nil
  end

  test "supports desktop header toggle, multi-file expand/collapse, hide whitespace, split view, and latest turn scope",
       ctx do
    ws_patch = """
    diff --git a/lib/b.ex b/lib/b.ex
    --- a/lib/b.ex
    +++ b/lib/b.ex
    @@ -1,3 +1,3 @@ defmodule B
    -  def ok, do: :ok
    +    def ok, do: :ok
    -old_val
    +new_val
    """

    Ontic.TestEnv.put(Diff,
      impl: Diff.Stub,
      notify: self(),
      answers: %{
        ctx.feat => %{
          uncommitted: [
            %{path: "lib/a.ex", added: 2, deleted: 1},
            %{path: "lib/b.ex", added: 2, deleted: 2}
          ],
          branch: [%{path: "lib/c.ex", status: :added, added: 1, deleted: 0}],
          patches: %{"lib/a.ex" => @a_ex, "lib/b.ex" => ws_patch}
        }
      }
    )

    {:ok, view, _html} = live(ctx.conn, "/chat/#{ctx.thread.id}")
    assert has_element?(view, "#header-diff-toggle")

    # Toggle open from desktop header icon button. An open Inspector makes room.
    view |> element("#inspector-toggle") |> render_click()
    assert has_element?(view, "#thread-inspector")
    view |> element("#header-diff-toggle") |> render_click()
    render_async(view)
    assert has_element?(view, "#diff-sheet")
    refute has_element?(view, "#thread-inspector")

    # So it does for the Diff in More, which stood behind it.
    view |> element("#diff-drawer-toggle") |> render_click()
    refute has_element?(view, "#diff-sheet")
    view |> element("#inspector-toggle") |> render_click()
    view |> element("#thread-more #diff-drawer-toggle") |> render_click()
    render_async(view)
    assert has_element?(view, "#diff-sheet")
    refute has_element?(view, "#thread-inspector")

    # Expand all opens multiple files at once.
    view |> element("#diff-expand-all") |> render_click()
    render_async(view)
    assert has_element?(view, "#diff-file-0[aria-expanded=true]")
    assert has_element?(view, "#diff-file-1[aria-expanded=true]")
    assert has_element?(view, "#diff-lines-0")
    assert has_element?(view, "#diff-lines-1")

    # Wide view exposes Split / Unified toggle.
    view |> element("#diff-wide") |> render_click()
    assert has_element?(view, "#diff-view-split")
    view |> element("#diff-view-split") |> render_click()
    assert has_element?(view, "#diff-lines-0[data-view=split]")

    # Hide whitespace turns whitespace-only del/add pair into context.
    view |> element("#diff-view-unified") |> render_click()
    assert has_element?(view, "#diff-lines-1-1[data-kind=del]")
    view |> element("#diff-whitespace") |> render_click()
    assert has_element?(view, "#diff-whitespace[aria-pressed=true]")
    refute has_element?(view, "#diff-lines-1-1[data-kind=del]")
    assert has_element?(view, "#diff-lines-1-2[data-kind=ctx]")

    # Collapse all closes every expanded file.
    view |> element("#diff-collapse-all") |> render_click()
    assert has_element?(view, "#diff-file-0[aria-expanded=false]")
    assert has_element?(view, "#diff-file-1[aria-expanded=false]")

    # Long refs can still wrap. The full base stays accessible beside Last turn.
    render_hook(view, "open_diff_turn", %{"files" => ["lib/b.ex"]})
    render_async(view)
    assert has_element?(view, "#diff-scope-turn", "Last turn")

    assert has_element?(
             view,
             ~s(#diff-scope-branch[aria-label="Branch vs origin/main"][title="Branch vs origin/main"]),
             "Branch vs main"
           )

    assert has_element?(view, "#diff-scope.flex-wrap.max-w-full")
    assert has_element?(view, "#diff-close[data-overlay-close]")
    assert has_element?(view, "#diff-file-0", "lib/b.ex")
    refute has_element?(view, "#diff-files", "lib/a.ex")

    # turn_diff_stats aggregates edit calls cleanly.
    stats =
      ThreadComponents.turn_diff_stats(%{
        calls: [
          %{family: :edit, target: "lib/a.ex", adds: 5, dels: 2, status: :completed},
          %{family: :edit, paths: ["lib/a.ex", "lib/b.ex"], adds: 3, dels: 1, status: :completed},
          %{family: :edit, target: "lib/d.ex", adds: 9, dels: 9, status: :failed},
          %{family: :ontic_write, write?: true, target: "Storage", status: :completed},
          %{family: :file, target: "lib/c.ex", status: :completed}
        ]
      })

    assert stats == %{adds: 8, dels: 3, files: ["lib/a.ex", "lib/b.ex"], count: 2}
  end

  @tag spec: "ontic.web.threads.req.turn_outcome"
  test "a turn's files have one count: under the reply, in its Work and on a linked machine" do
    edit = fn id, path, status ->
      "Edit"
      |> Ontic.Activity.call(%{"file_path" => path, "old_string" => "a", "new_string" => "b"})
      |> Map.merge(%{call_id: id, status: status})
    end

    patch =
      "apply_patch"
      |> Ontic.Activity.call(%{
        "changes" =>
          for(p <- ~w(/r/web/index.ex /r/lib/new.ex), do: %{"path" => p, "diff" => "+a"})
      })
      |> Map.merge(%{call_id: "p", status: :completed})

    # Two files share a name, one is edited twice, and two calls changed nothing.
    calls = [
      edit.("1", "/r/lib/index.ex", :completed),
      edit.("2", "/r/web/index.ex", :completed),
      edit.("3", "/r/web/index.ex", :completed),
      edit.("4", "/r/lib/failed.ex", :failed),
      edit.("5", "/r/lib/denied.ex", :denied),
      patch
    ]

    assert ThreadComponents.outcome_words(%{calls: calls}) == "Edited 3 files"
    assert "Edited 3 files " <> _ = Ontic.Activity.run_text(calls)

    run = %{id: "r1", type: :run, at: nil, calls: calls}
    sent = run |> RemoteActivity.run_json() |> Jason.encode!() |> Jason.decode!()

    assert "Edited 3 files " <> _ =
             Ontic.Activity.run_text(RemoteActivity.run(sent, "studio").calls)
  end
end
