defmodule OnticWeb.RowMenusTest do
  # Stage RAIL_CTX1: the rail's token size, and the right-click menus on
  # rail projects, chat agents, /agents, /workers and ticket rows, each on
  # the one .RowMenu listener and nothing in the DOM at rest.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Projects, Repo, ToolsHelpers}
  alias Ontic.Agents.Presence
  alias Ontic.Bw.Store
  alias Ontic.Workers.Worker
  alias OnticWeb.{TicketComponents, WorkersLive}

  setup :register_and_log_in_owner

  setup do
    owner = self()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    %{s: ToolsHelpers.seed!()}
  end

  describe "the rail's token size" do
    @tag spec: "ontic.web.shell.req.rail_tokens"
    test "a row whose live session passed 100,000 tokens reads its size; a shorter one reads none",
         %{conn: conn} do
      big = agent!()
      small = agent!()

      ToolsHelpers.session!(big, %{
        usage: %{
          "input" => 2_000,
          "cache_read" => 120_000,
          "cache_write" => 18_000,
          "output" => 2_300
        }
      })

      ToolsHelpers.session!(small, %{usage: %{"input" => 4_000, "output" => 900}})

      rows = Presence.threads([Agents.get(big.id), Agents.get(small.id)])
      assert Enum.find(rows, &(&1.slug == big.slug)).tokens == 142_300
      assert Enum.find(rows, &(&1.slug == small.slug)).tokens == nil

      {:ok, view, _html} = live(conn, ~p"/agents")
      assert has_element?(view, "#thread-row-#{big.slug} [data-tokens]", "142k")

      assert has_element?(
               view,
               "#thread-row-#{big.slug} [data-tokens] .sr-only",
               "tokens this session"
             )

      refute has_element?(view, "#thread-row-#{small.slug} [data-tokens]")
    end
  end

  describe "the rail" do
    @tag spec: ["ontic.web.shell.req.row_menus", "ontic.web.shell.req.rail_menu"]
    test "a pinned project's row opens its menu, and Unpin from sidebar unpins it", %{conn: conn} do
      u = System.unique_integer([:positive])

      {:ok, project} =
        Projects.create(:owner, %{name: "Menus #{u}", slug: "menus-#{u}", domain: :work})

      {:ok, view, _html} = live(conn, ~p"/projects")

      assert has_element?(
               view,
               "#rail-menus[phx-hook$=RowMenu][data-rows*='[id^=nav-projects-]']"
             )

      refute has_element?(view, "#rail-ctx-menu")

      open_rail(view, "nav-projects-" <> project.slug)
      assert has_element?(view, "#rail-ctx-menu[data-opener='nav-projects-#{project.slug}']")
      assert has_element?(view, "#rail-ctx-project-new", "New thread in #{project.name}")
      # No board, so no Tickets.
      refute has_element?(view, "#rail-ctx-project-tickets")

      assert has_element?(
               view,
               "#rail-ctx-project-worktrees[href='/projects/#{project.slug}?tab=worktrees']"
             )

      assert has_element?(
               view,
               "#rail-ctx-project-backfill[href='/projects/#{project.slug}?tab=backfill']"
             )

      assert has_element?(view, "#rail-ctx-copy-slug[data-copy-menu='#{project.slug}']")
      assert has_element?(view, "#rail-ctx-project-unpin", "Unpin from sidebar")

      view |> element("#rail-ctx-project-unpin") |> render_click()
      refute Repo.reload!(project).rail_pinned
      assert has_element?(view, "#toast-info", "Unpinned #{project.name} from the sidebar.")
      refute has_element?(view, "#rail-ctx-menu")
    end
  end

  describe "/agents" do
    @tag spec: "ontic.web.shell.req.row_menus"
    test "a chat agent's row opens its chat, a new thread, its page and its slug; a template only the last two",
         %{conn: conn, s: s} do
      {:ok, view, _html} = live(conn, ~p"/agents")
      assert has_element?(view, "#agents-menus[phx-hook$=RowMenu][data-rows='[id^=agent-row-]']")
      refute has_element?(view, "#agents-ctx-menu")

      open(view, "agent-row-" <> s.pm.slug)
      assert has_element?(view, "#agents-ctx-menu[data-opener='agent-row-#{s.pm.slug}']")
      assert has_element?(view, "#agents-ctx-open[href='/chat/#{s.pm.slug}']", "Open chat")
      assert has_element?(view, "#agents-ctx-new", "New thread")
      assert has_element?(view, "#agents-ctx-edit[href='/agents/#{s.pm.slug}']", "Edit agent")
      assert has_element?(view, "#agents-ctx-copy-slug[data-copy-menu='#{s.pm.slug}']")

      open(view, "agent-row-" <> s.worker.slug)
      refute has_element?(view, "#agents-ctx-open")
      refute has_element?(view, "#agents-ctx-new")
      assert has_element?(view, "#agents-ctx-edit")
      assert has_element?(view, "#agents-ctx-copy-slug[data-copy-menu='#{s.worker.slug}']")

      render_hook(view, "ctx_close", %{})
      refute has_element?(view, "#agents-ctx-menu")
    end
  end

  describe "/workers" do
    @tag spec: "ontic.web.shell.req.row_menus"
    test "a running worker offers its thread, its ref and Stop; a failed one Try again", %{
      conn: conn,
      s: s
    } do
      live_ref = "bw-rm#{System.unique_integer([:positive])}"
      failed_ref = "bw-rm#{System.unique_integer([:positive])}"

      worker!(live_ref, :started)
      worker!(failed_ref, :failed)
      ToolsHelpers.session!(s.worker, %{kind: :worker, ticket_ref: live_ref, status: :running})

      {:ok, view, _html} = live(conn, ~p"/workers")
      render_async(view)

      assert has_element?(
               view,
               "#workers-menus[phx-hook$=RowMenu][data-rows='#workers > [id^=worker-], #workers-stuck > [id^=worker-], #workers-new-rows > [id^=worker-], #workers-remote > [id^=worker-], #workers-remote-stuck > [id^=worker-]']"
             )

      refute has_element?(view, "#workers-ctx-menu")

      open(view, "worker-" <> live_ref)
      assert has_element?(view, "#workers-ctx-menu[data-opener='worker-#{live_ref}']")
      assert has_element?(view, "#workers-ctx-open[href='/chat/#{live_ref}']", "Open thread")
      assert has_element?(view, "#workers-ctx-copy-ref[data-copy-menu='#{live_ref}']")
      assert has_element?(view, "#workers-ctx-stop", "Stop")
      refute has_element?(view, "#workers-ctx-retry")
      refute has_element?(view, "#workers-ctx-pr")
      refute has_element?(view, "#workers-ctx-diff")

      open(view, "worker-" <> failed_ref)
      assert has_element?(view, "#workers-ctx-retry", "Retry")
      refute has_element?(view, "#workers-ctx-open")
      refute has_element?(view, "#workers-ctx-stop")
      assert has_element?(view, "#workers-ctx-dismiss")
    end

    @tag spec: ["ontic.web.shell.req.row_menus", "ontic.workers.stop"]
    test "Dismiss on a crashed worker marks it stopped, from its card or its rail row", %{
      conn: conn,
      s: s
    } do
      [first, second] =
        for _ <- 1..2 do
          ref = "bw-rm#{System.unique_integer([:positive])}"
          worker!(ref, :started)

          ToolsHelpers.session!(s.worker, %{
            kind: :worker,
            ticket_ref: ref,
            status: :ended,
            end_reason: :crashed,
            ended_at: DateTime.utc_now()
          })

          ref
        end

      {:ok, view, _html} = live(conn, ~p"/workers")
      render_async(view)
      assert has_element?(view, "#rail-needs-you #thread-row-#{first}")
      assert has_element?(view, "#worker-#{first}-dismiss", "Dismiss")
      refute has_element?(view, "#worker-#{first}-stop")

      open(view, "worker-" <> first)
      refute has_element?(view, "#workers-ctx-stop")
      view |> element("#workers-ctx-dismiss") |> render_click()

      assert has_element?(view, "#toast-info", "Dismissed #{first}.")
      assert has_element?(view, "#toast-info-undo")
      assert has_element?(view, "#worker-#{first}-state", "Stopped by you")
      refute has_element?(view, "#worker-#{first}-dismiss")

      # Undo brings the dismissed worker back as stuck.
      view |> element("#toast-info-undo") |> render_click()
      refute Ontic.Workers.get(first).stopped_at

      # Remote workers do not expose swipe-to-dismiss because remote_dismiss has no Undo.
      assert OnticWeb.RailTriage.swipe_actions(%{
               instance: "annex",
               ref: "bw-remote-1",
               slug: "bw-remote-1",
               presence: :stuck,
               pins?: true
             }) == %{right: [:pin], left: []}

      # Dismiss again via the worker row action, leaving it stopped for the rest of the check.
      open(view, "worker-" <> first)
      view |> element("#workers-ctx-dismiss") |> render_click()
      assert Ontic.Workers.get(first).stopped_at

      # A stale Undo (e.g. if the worker already restarted) reports an error toast instead of
      # failing silently.
      {:ok, _} =
        Ontic.Ledger.transact({:system, :test}, "Simulate worker restart", fn _change ->
          first
          |> Ontic.Workers.get()
          |> Ecto.Changeset.change(stopped_at: nil)
          |> Ontic.Repo.update()
        end)

      view |> element("#toast-info-undo") |> render_click()
      assert has_element?(view, "#toast-error", "already back")

      # Re-dismiss cleanly for the rest of the test.
      open(view, "worker-" <> first)
      view |> element("#workers-ctx-dismiss") |> render_click()
      assert Ontic.Workers.get(first).stopped_at

      open_rail(view, "thread-row-" <> second)
      view |> element("#rail-ctx-dismiss", "Dismiss") |> render_click()
      assert has_element?(view, "#toast-info", "Dismissed #{second}.")
      assert Ontic.Workers.get(second).stopped_at

      {:ok, view, _html} = live(conn, ~p"/workers")
      render_async(view)
      refute has_element?(view, "#thread-row-#{first}")
      refute has_element?(view, "#thread-row-#{second}")
      assert has_element?(view, "#worker-#{second}-state", "Stopped by you")
    end

    @tag spec: "ontic.workers.stop"
    test "a list read before Dismiss and answered after it changes nothing", %{conn: conn, s: s} do
      ref = "bw-rm#{System.unique_integer([:positive])}"
      worker!(ref, :started)

      ToolsHelpers.session!(s.worker, %{
        kind: :worker,
        ticket_ref: ref,
        status: :ended,
        end_reason: :crashed,
        ended_at: DateTime.utc_now()
      })

      {:ok, view, _html} = live(conn, ~p"/workers")
      render_async(view)

      # The page's own callbacks, run here, so that the old answer waits in this mailbox.
      {:noreply, socket} =
        WorkersLive.handle_info(:reload, :sys.get_state(view.pid).socket)

      assert_receive {_live_view, :async_result, {:start, {_ref, nil, :load_workers, old}}}, 5_000
      assert {:ok, _read} = old
      crashed = socket.assigns.cards[ref]

      {:noreply, socket} = WorkersLive.handle_event("dismiss", %{"ticket" => ref}, socket)
      dismissed = socket.assigns.cards[ref]
      assert dismissed != crashed

      {:noreply, socket} = WorkersLive.handle_async(:load_workers, old, socket)
      assert socket.assigns.cards[ref] == dismissed
    end
  end

  describe "/projects" do
    @tag spec: "ontic.web.shell.req.row_menus"
    test "project rows open a context menu with Archive and Undo", %{conn: conn} do
      u = System.unique_integer([:positive])

      {:ok, project} =
        Projects.create(:owner, %{
          name: "Swipe Proj #{u}",
          slug: "swipe-proj-#{u}",
          description: "Tracks daily triage work",
          domain: :work
        })

      {:ok, view, _html} = live(conn, ~p"/projects")
      row = "project-row-" <> project.slug

      # Scope to the row link so closest() on #project-row-description-<slug> resolves the row link.
      assert has_element?(
               view,
               "#projects-menus[phx-hook$=RowMenu][data-rows*='a[id^=project-row-]'] a##{row} #project-row-description-#{project.slug}"
             )

      refute has_element?(view, "#projects-ctx-menu")

      open(view, row)
      assert has_element?(view, "#projects-ctx-menu[data-opener='#{row}']")
      assert has_element?(view, "#projects-ctx-new", "New thread in #{project.name}")
      assert has_element?(view, "#projects-ctx-edit[href='/projects/#{project.slug}/edit']")
      assert has_element?(view, "#projects-ctx-copy-slug[data-copy-menu='#{project.slug}']")
      assert has_element?(view, "#projects-ctx-archive", "Archive project")
      assert has_element?(view, "#projects-ctx-menu-annotate", "Annotate page")
      assert has_element?(view, "#projects-ctx-menu-part", "Comment on a part")

      view |> element("#projects-ctx-archive") |> render_click()
      assert Repo.reload!(project).archived_at
      assert has_element?(view, "#archive-project-toast-undo")

      view |> element("#archive-project-toast-undo") |> render_click()
      refute Repo.reload!(project).archived_at
    end
  end

  describe "ticket rows" do
    setup do
      u = System.unique_integer([:positive])
      path = "/row-menus/#{u}/board"

      :ok =
        Store.put_for_test(%{path: path, domain: :work}, [
          %{"id" => "rm-1a", "title" => "Draw the menu", "status" => "open"},
          %{"id" => "rm-2a", "title" => "Old work", "status" => "closed"}
        ])

      board = Enum.find(Store.boards(), &(&1.path == path))
      %{board: board}
    end

    @tag spec: "ontic.web.shell.req.row_menus"
    test "on /tickets an open ticket offers Start worker, a closed one does not", %{
      conn: conn,
      board: board
    } do
      {:ok, view, _html} = live(conn, ~p"/tickets?status=all")
      key = TicketComponents.ticket_key(board.slug, "rm-1a")
      assert has_element?(view, "#ticket-menus[phx-hook$=RowMenu]")
      assert has_element?(view, "#ticket-card-#{key}")
      refute has_element?(view, "#tickets-ctx-menu")

      open(view, "ticket-card-" <> key)
      assert has_element?(view, "#tickets-ctx-menu[data-opener='ticket-card-#{key}']")
      assert has_element?(view, "#tickets-ctx-menu-open[href='/tickets/#{board.slug}/rm-1a']")

      assert has_element?(
               view,
               "#tickets-ctx-menu-start[href='/workers?start=worker&ticket=rm-1a&board=#{board.slug}']",
               "Start worker"
             )

      assert has_element?(view, "#tickets-ctx-menu-copy-ref[data-copy-menu='rm-1a']")

      assert has_element?(
               view,
               "#tickets-ctx-menu-copy-link[data-copy-here][data-copy-menu='/tickets/#{board.slug}/rm-1a']"
             )

      open(view, "ticket-card-" <> TicketComponents.ticket_key(board.slug, "rm-2a"))
      refute has_element?(view, "#tickets-ctx-menu-start")
    end
  end

  defp open(view, row), do: render_hook(view, "ctx_open", %{"row" => row, "x" => 120, "y" => 200})

  defp open_rail(view, row) do
    view
    |> with_target("#rail")
    |> render_hook("ctx_open", %{"row" => row, "x" => 120, "y" => 200})
  end

  defp agent! do
    u = System.unique_integer([:positive])

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "rm-#{u}",
        name: "Menus #{u}",
        kind: :chat,
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :ask
      })

    agent
  end

  # A worker row written as the system would (the workers table is
  # audited).
  defp worker!(ref, status, attrs \\ []) do
    {:ok, {_change, worker}} =
      Ontic.Ledger.transact({:system, :test}, "A worker for the test", fn _change ->
        {:ok,
         Repo.insert!(%Worker{
           ticket_ref: ref,
           worktree: attrs[:worktree],
           title: "Menu work #{ref}",
           repo: "octocat/ontic",
           status: status,
           harness: :claude,
           profile: "work",
           domain: :work,
           session_ids: [],
           error: if(status == :failed, do: "The worktree could not be made.")
         })}
      end)

    worker
  end
end
