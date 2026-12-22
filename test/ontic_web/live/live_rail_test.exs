defmodule OnticWeb.LiveRailTest do
  # Rail rows from one live source (ontic.web.shell.req.live_rail): a
  # status change reaches every page's rail and /threads after one read,
  # however many announcements arrive, and the rail reads nothing while
  # the page around it renders. The tests play the 200 ms clock: they read
  # the armed timer and send its tick themselves.
  # async: false -- subscribes to global PubSub threads topic
  use OnticWeb.ConnCase, async: false

  @moduletag :web_pages

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ontic.{Repo, ToolsHelpers}
  alias Ontic.Agents.Presence
  alias Ontic.Sessions.Session
  alias OnticWeb.Live.Shell

  setup [:register_and_log_in_owner, :rail_by_attention]

  @tag spec: "ontic.web.shell.req.places_dock"
  test "the toolbar and More use the same focus on mount and every switch", %{conn: conn} do
    ToolsHelpers.seed!()
    use_usage_fixture()

    previous = OnticWeb.DomainFocus.get()
    on_exit(fn -> OnticWeb.DomainFocus.set(previous) end)
    OnticWeb.DomainFocus.set(:personal)
    {:ok, view, _} = live(conn, "/threads")
    render_async(view)

    for focus <- [:personal, :all, :work, :personal] do
      OnticWeb.DomainFocus.set(focus)
      render(view)

      for strip <- ["#rail-toolbar #toolbar-rings", "#more-focus + #more-rings"] do
        assert has_element?(view, "#{strip} a[href^='/usage?profile=']")
        assert has_element?(view, "#{strip} a[title*='personal']") == (focus != :work)
        assert has_element?(view, "#{strip} a[title*='work']") == (focus != :personal)
      end

      refute has_element?(view, "#toolbar-usage")
      assert has_element?(view, "#more-rings a[phx-click*='more-sheet']")
    end
  end

  @tag spec: "ontic.web.shell.req.waiting_count"
  test "the rail states what is waiting and shows the number once", %{conn: conn} do
    ToolsHelpers.seed!()
    waiting = Ontic.Attention.count()
    assert waiting > 1

    html = conn |> get(~p"/") |> html_response(200) |> LazyHTML.from_document()
    subtitle = LazyHTML.query(html, "#nav-home [data-word]")
    assert Enum.count(subtitle) == 1
    assert String.trim(LazyHTML.text(subtitle)) == ""
    assert Enum.empty?(LazyHTML.query(html, "#nav-home-count"))

    {:ok, view, _html} = live(conn, ~p"/threads")
    assert has_element?(view, "#nav-home-count", Integer.to_string(waiting))
    assert has_element?(view, "#nav-home [data-word]", ~r/^Waiting on you$/)
    assert has_element?(view, "#threads-home-count", Integer.to_string(waiting))
    assert has_element?(view, "#threads-home [data-word]", ~r/^Waiting on you$/)
  end

  # The queries the view's process runs while `fun` runs, by table.
  defp queries(view, fun) do
    test = self()
    id = "live-rail-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      id,
      [:ontic, :repo, :query],
      fn _event, _measurements, meta, pid ->
        if self() == pid, do: send(test, {:query, meta.source})
      end,
      view.pid
    )

    fun.()
    # A shell tick queues the rail refresh back to the view. Let the tick
    # queue it before render asks the view to synchronize.
    _ = :sys.get_state(view.pid)
    _ = render(view)
    :telemetry.detach(id)
    drain([])
  end

  defp drain(acc) do
    receive do
      {:query, source} -> drain([source | acc])
    after
      0 -> Enum.frequencies(acc)
    end
  end

  # The read the page has armed: its token and its timer.
  defp armed(view), do: :sys.get_state(view.pid).socket.private[:ontic_threads]

  @tag spec: "ontic.web.shell.req.live_fields"
  test "activity reaches both lists without SQL and the clock leaves with the turn", %{conn: conn} do
    s = ToolsHelpers.seed!()
    session = ToolsHelpers.session!(s.worker, %{kind: :worker, ticket_ref: "bw-clock"})
    start = Repo.get_by!(Ontic.Sessions.Turn, session_id: session.id).started_at
    row = "#thread-row-bw-clock"

    for route <- [~p"/threads", ~p"/projects"] do
      {:ok, view, _} = live(conn, route)
      render_async(view)
      if route == "/threads", do: view |> element("#threads-workers-toggle") |> render_click()

      assert has_element?(
               view,
               row <> " [data-elapsed] time[data-since='#{DateTime.to_iso8601(start)}']"
             )

      assert has_element?(view, row <> " [data-current-activity]", "Thinking")

      assert queries(view, fn -> send(view.pid, {:rail_activity, session.id, "Reading"}) end) ==
               %{}

      assert has_element?(view, row <> " [data-current-activity]", "Reading")
      assert armed(view) == nil
    end

    {:ok, view, _} = live(conn, ~p"/threads")
    render_async(view)
    view |> element("#threads-workers-toggle") |> render_click()
    Repo.update_all(from(x in Session, where: x.id == ^session.id), set: [status: :idle])
    Presence.announce(session)
    {token, _} = armed(view)
    send(view.pid, {:shell_threads, token})
    assert has_element?(view, row <> "[data-presence=idle]")
    refute has_element?(view, row <> " [data-elapsed]")
    refute has_element?(view, row <> " [data-current-activity]")
  end

  describe "a thread's row follows its session" do
    @tag spec: ["ontic.web.shell.req.live_rail", "ontic.web.shell.scn.row_follows_one_read"]
    test "a burst of announcements arms one read, and its tick moves the row on the desk and on /threads",
         %{conn: conn} do
      s = ToolsHelpers.seed!()

      worker =
        ToolsHelpers.session!(s.worker, %{kind: :worker, ticket_ref: "bw-7q2", status: :idle})

      {:ok, desk, _html} = live(conn, ~p"/chat/triage-pm")
      {:ok, phone, _html} = live(conn, ~p"/threads")
      render_async(phone)
      phone |> element("#threads-workers-toggle") |> render_click()

      for view <- [desk, phone] do
        assert has_element?(view, "#thread-row-bw-7q2[data-presence=idle]")
        assert armed(view) == nil
      end

      # bw-7q2 starts a turn from the phone: its record holds the status,
      # then the session announces it, three times in a burst here.
      Repo.update_all(from(x in Session, where: x.id == ^worker.id), set: [status: :running])

      quiet =
        queries(desk, fn -> for _ <- 1..3, do: Presence.announce(worker) end)

      assert quiet == %{}

      # Take both timers before the desk read can outlast the phone's debounce.
      ticks =
        for view <- [desk, phone] do
          assert {token, timer} = armed(view)
          assert Process.cancel_timer(timer) in 1..200
          {view, token}
        end

      for {view, token} <- ticks do
        assert has_element?(view, "#thread-row-bw-7q2[data-presence=idle]")

        read = queries(view, fn -> send(view.pid, {:shell_threads, token}) end)

        # One read of the rows (the agents, the holds, the live children's
        # lines, the chats' and the workers' newest sessions, the live
        # helpers, the projects the agents lead [via subquery], their open
        # project threads, their newest sessions' turns and the workers'
        # rows), the Workers count and the thread groups.
        assert Map.delete(read, nil) == %{
                 "agents" => 1,
                 "holds" => 1,
                 "lines" => 1,
                 "sessions" => 3,
                 "thread_groups" => 1,
                 "threads" => 1,
                 "turns" => 1,
                 "workers" => 2
               }

        assert armed(view) == nil
        assert has_element?(view, "#thread-row-bw-7q2[data-presence=working]")

        assert has_element?(
                 view,
                 "#thread-row-bw-7q2 [data-word]:not(.sr-only)",
                 Presence.word(:working)
               )

        # The timer's own tick, once the test's has run, reads nothing.
        assert queries(view, fn -> send(view.pid, {:shell_threads, token}) end) == %{}
      end

      assert has_element?(desk, "#rail-fleet #thread-row-bw-7q2")
      refute has_element?(desk, "#rail-scroll #thread-row-bw-7q2")
      assert has_element?(phone, "#threads-fleet #thread-row-bw-7q2")
    end

    @tag spec: ["ontic.web.shell.req.fleet_split", "ontic.web.shell.req.rail_width"]
    test "the rail splits the Worker fleet from Chats behind a handle that counts it, and tucks it away with no worker",
         %{conn: conn} do
      s = ToolsHelpers.seed!()
      {:ok, view, _html} = live(conn, ~p"/workers")

      # No worker: Chats keep the rail, and only the width handle shows.
      refute has_element?(view, "#rail-split-handle")
      refute has_element?(view, "#rail-fleet")
      assert has_element?(view, "#rail.\\@container > #rail-width-handle[role=separator]")
      assert has_element?(view, "#rail-width-handle[aria-orientation=vertical][tabindex='0']")

      # The rail's own bounds: 260 to 480 px on the layout-side token.
      assert has_element?(
               view,
               "#rail-width-handle[data-axis=x][data-resize-target=rail][data-min='260'][data-max='480']" <>
                 "[data-var='--o-layout-side'][data-key='ontic:rail-width']"
             )

      running = ToolsHelpers.session!(s.worker, %{kind: :worker, ticket_ref: "bw-7q2"})

      ToolsHelpers.session!(s.worker, %{
        kind: :worker,
        ticket_ref: "bw-9zz",
        status: :ended,
        end_reason: :crashed
      })

      ToolsHelpers.session!(s.worker, %{kind: :worker, ticket_ref: "bw-3ii", status: :idle})

      Presence.announce(running)
      {token, _timer} = armed(view)
      send(view.pid, {:shell_threads, token})
      _ = :sys.get_state(view.pid)

      assert has_element?(
               view,
               "#rail-split-handle[role=separator][aria-orientation=horizontal][aria-controls=rail-fleet]"
             )

      # The pane never goes under 72 px and leaves Chats 120.
      assert has_element?(
               view,
               "#rail-split-handle[data-axis=y][data-resize-target=rail-fleet][data-keep=rail-scroll]" <>
                 "[data-min='72'][data-keep-min='120'][data-key='ontic:rail-fleet-height']"
             )

      # Active means working or waiting, so the stuck worker shows its own count.
      assert has_element?(view, "#rail-fleet-count", "1")
      assert has_element?(view, "#rail-fleet-stuck", "1 stuck")
      refute has_element?(view, "#rail-fleet-working")

      # The stuck worker leads, and neither stands among the chats.
      assert has_element?(view, "#rail-fleet section > a:first-of-type#thread-row-bw-9zz")
      assert has_element?(view, "#rail-fleet #thread-row-bw-7q2")
      refute has_element?(view, "#rail-scroll #thread-row-bw-7q2")
      refute has_element?(view, "#rail-scroll #thread-row-bw-9zz")
      assert has_element?(view, "#rail-scroll #nav-home")

      # The idle worker counts nowhere and folds under one closed line.
      assert has_element?(
               view,
               "#rail-fleet details[data-worker-fold]:not([open]) #thread-row-bw-3ii"
             )

      assert has_element?(view, "#rail-fleet [data-fold-label]", "1 idle")
      refute has_element?(view, "#rail-fleet section > a#thread-row-bw-3ii")

      # One project, so the pane draws no project heading.
      refute has_element?(view, "#rail-fleet h2")
    end
  end

  describe "the fleet counts what is active" do
    @tag spec: "ontic.web.shell.req.fleet_split"
    test "the handle and each project's heading count working and waiting workers, and idle ones fold",
         %{conn: conn} do
      ToolsHelpers.seed!()
      {:ok, view, _html} = live_isolated(conn, OnticWeb.RailProbeLive)
      now = DateTime.utc_now()

      row = fn ref, presence, project, attrs ->
        Map.merge(
          %{
            slug: ref,
            label: ref,
            ref: ref,
            sub: Presence.word(presence),
            path: "/chat/" <> ref,
            mark: :template,
            presence: presence,
            harness: :claude,
            count: 0,
            project: project,
            last_active_at: now,
            created_at: now
          },
          Map.new(attrs)
        )
      end

      OnticWeb.Rail.refresh(view.pid, %{
        "working" => [row.("ont-1", :working, "Ontic", [])],
        "needs-you" => [
          row.("ont-2", :stuck, "Ontic", []),
          row.("atl-1", :waiting, "Cedar", count: 1)
        ],
        "quiet" => [row.("ont-3", :idle, "Ontic", [])]
      })

      _ = render(view)

      assert has_element?(view, "#rail-fleet-count", "2")
      assert has_element?(view, "#rail-fleet-stuck", "1 stuck")
      assert has_element?(view, "[data-fleet-project=Ontic] [data-fleet-count]", "1")
      assert has_element?(view, "[data-fleet-project=Cedar] [data-fleet-count]", "1")

      # The stuck worker keeps its row; the idle one folds.
      assert has_element?(view, "[data-fleet-project=Ontic] > a#thread-row-ont-2")

      assert has_element?(
               view,
               "[data-fleet-project=Ontic] details[data-worker-fold] #thread-row-ont-3"
             )

      refute has_element?(view, "[data-fleet-project=Cedar] details[data-worker-fold]")
    end
  end

  describe "the rail reads nothing while it renders" do
    @tag spec: [
           "ontic.web.shell.req.live_rail",
           "ontic.web.shell.scn.rail_reads_at_mount",
           "ontic.web.shell.req.active_state",
           "ontic.web.shell.req.current_state"
         ]
    test "moving the current row and the count runs no query, and new rows bring one Workers count",
         %{conn: conn} do
      ToolsHelpers.seed!()
      {:ok, view, _html} = live_isolated(conn, OnticWeb.RailProbeLive)
      assert has_element?(view, "#rail #rail-settings[aria-current=page]")
      assert has_element?(view, "#rail-threads #thread-row-triage-pm")

      moves =
        queries(view, fn ->
          send(view.pid, {:put, nav_active: {:thread, "triage-pm"}, waiting: 3})
          _ = render(view)
          send(view.pid, {:put, nav_active: :home, waiting: 1})
          _ = render(view)
          send(view.pid, {:put, nav_active: :workers, waiting: 0})
        end)

      assert moves == %{}
      assert has_element?(view, "#rail #nav-workers[aria-current=page]")

      row = %{
        slug: "bw-7q2",
        label: "bw-7q2",
        ref: "bw-7q2",
        sub: Presence.word(:working),
        path: "/chat/bw-7q2",
        mark: :template,
        presence: :working,
        harness: :claude,
        count: 0
      }

      rows = queries(view, fn -> OnticWeb.Rail.refresh(view.pid, %{"working" => [row]}) end)

      # New rows bring the Workers count and the thread groups, one read each
      # (ontic.web.shell.req.thread_groups).
      assert rows == %{"workers" => 1, "thread_groups" => 1}
      assert has_element?(view, "#rail-fleet #thread-row-bw-7q2")
      refute has_element?(view, "#rail-threads #thread-row-bw-7q2")
      refute has_element?(view, "#thread-row-triage-pm")
    end

    @tag spec: [
           "ontic.web.shell.req.rail",
           "ontic.web.shell.req.places_dock",
           "ontic.web.shell.req.pick_stored",
           "ontic.web.shell.req.activity_mode"
         ]
    test "the toolbar keeps places and settings outside the resizable thread list",
         %{conn: conn} do
      for item <- Ontic.Pending.list_open(DateTime.utc_now()) do
        {:ok, _} = Ontic.Pending.settle(:owner, item.id)
      end

      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(
               view,
               "#rail #instance-menu-button",
               "Running on #{OnticWeb.ShellComponents.instance_name()}"
             )

      assert has_element?(view, "#rail #nav-home", "Chief of staff")
      refute has_element?(view, "#nav-home-count")

      for group <- ~w(needs-you working), do: refute(has_element?(view, "#rail-#{group}"))

      assert has_element?(view, "#rail-toolbar #toolbar-home[href='/']")
      assert has_element?(view, "#rail-toolbar #toolbar-usage[href='/usage']")
      assert has_element?(view, "#rail-toolbar #toolbar-search[aria-controls=palette]")
      assert has_element?(view, "#rail-head h2", "Threads")

      assert has_element?(
               view,
               "#rail-head #rail-history + #rail-new-thread[aria-label='New thread']",
               ~r/^New$/
             )

      refute has_element?(view, "#rail-footer")
      refute has_element?(view, "#rail-scroll #rail-places")

      tiles =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("nav#rail-places > a")

      assert LazyHTML.attribute(tiles, "href") ==
               ~w(/projects /workers /prs /schedules /tickets /agents /memory)

      for label <- [
            "Projects",
            "Workers",
            "Pull requests",
            "Schedules",
            "Tickets",
            "Agents",
            "Memory"
          ],
          do:
            assert(
              has_element?(view, "#rail-toolbar #rail-places a[title='#{label}'] .sr-only", label)
            )

      refute has_element?(view, "#rail-places a[href='/look']")
      refute has_element?(view, "#rail-settings-sheet")
      view |> element("#rail-settings") |> render_click()
      assert has_element?(view, "#rail-settings[aria-expanded=true]")
      assert has_element?(view, "#rail-settings-sheet #theme-segment")

      toolbar = view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#rail-toolbar")

      assert LazyHTML.attribute(
               LazyHTML.query(
                 toolbar,
                 "#toolbar-home, #rail-places, #toolbar-usage, #toolbar-search, #rail-settings"
               ),
               "id"
             ) ==
               ~w(toolbar-home rail-places toolbar-usage toolbar-search rail-settings)
    end
  end

  describe "projects and repeated changes" do
    @tag spec: ["ontic.web.shell.req.live_rail", "ontic.web.shell.req.rail"]
    test "pinning and unpinning a project moves its row under Projects after one read", %{
      conn: conn
    } do
      ToolsHelpers.seed!()

      {:ok, project} =
        Ontic.Projects.create(:owner, %{name: "Cedar", slug: "cedar", domain: :work})

      pin = fn pinned? ->
        {:ok, _} =
          Ontic.Ledger.transact({:system, :test}, "Pin", fn _change ->
            {:ok,
             Repo.update_all(from(p in Ontic.Projects.Project, where: p.id == ^project.id),
               set: [rail_pinned: pinned?]
             )}
          end)

        notice = %{change_id: Ecto.UUID.generate(), tables: ["projects"], project_ids: []}
        Phoenix.PubSub.broadcast(Ontic.PubSub, Shell.projects_topic(), {:ledger_changed, notice})
      end

      pin.(false)
      {:ok, view, _html} = live(conn, ~p"/look")
      refute has_element?(view, "#nav-projects-cedar")

      pin.(true)
      pin.(true)
      assert {token, timer} = private(view)[:ontic_projects]
      assert Process.read_timer(timer) in 1..200

      read = queries(view, fn -> send(view.pid, {:shell_projects, token}) end)
      # One read of the pinned projects, in its savepoint.
      assert Map.delete(read, nil) == %{"projects" => 1}
      assert has_element?(view, "#rail-projects #nav-projects-cedar[href='/projects/cedar']")
      assert private(view)[:ontic_projects] == nil

      pin.(false)
      {token, _timer} = private(view)[:ontic_projects]
      send(view.pid, {:shell_projects, token})
      # The tick queues the rail refresh back to the view; let it land first.
      _ = :sys.get_state(view.pid)
      refute has_element?(view, "#nav-projects-cedar")
      assert has_element?(view, "#nav-projects-triage")
    end
  end

  defp private(view), do: :sys.get_state(view.pid).socket.private
end
