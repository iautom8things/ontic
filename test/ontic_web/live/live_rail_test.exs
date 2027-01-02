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

  alias Ontic.{Agents, Repo, Threads, ToolsHelpers}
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

  @tag spec: ["ontic.runtime.session.req.chat_settle_snooze", "ontic.agents.archive_lifecycle"]
  test "Home's row stays while the chief of staff is settled or archived, and Home offers Restore",
       %{conn: conn} do
    ToolsHelpers.seed!()
    chief = Agents.get("chief-of-staff")

    listed? = fn ->
      for({_, rows} <- Shell.threads(), r <- rows, do: r.slug) |> Enum.member?(chief.slug)
    end

    assert listed?.()

    {:ok, chief} = Agents.settle(chief)
    refute listed?.()
    {:ok, home, _html} = live(conn, ~p"/")
    assert has_element?(home, "#nav-home[aria-current=page]", "Home")
    assert has_element?(home, "#home-ask-chief", "Ask #{chief.name}")
    {:ok, look, _html} = live(conn, ~p"/look")
    assert has_element?(look, "#look-ask[href='/chat/chief-of-staff']")
    {:ok, chief} = Agents.unsettle(chief)

    for slug <- ~w(chief-of-staff plain), do: {:ok, _} = Agents.archive(:owner, slug)
    refute listed?.()
    assert %{archived_at: nil} = Threads.default_agent()
    {:ok, look, _html} = live(conn, ~p"/look")
    refute has_element?(look, "#look-ask")

    {:ok, home, _html} = live(conn, ~p"/")
    assert has_element?(home, "#home-archived", "#{chief.name} is archived.")
    assert has_element?(home, "#nav-home", "Home")
    refute has_element?(home, "#home-ask-chief")

    # The page closes as it redirects, and a read it still runs would take the connection along.
    render_async(home)
    home |> element("#restore-chief") |> render_click()
    assert_redirect(home, ~p"/")
    assert %{archived_at: nil} = Agents.get("chief-of-staff")
    {:ok, home, _html} = live(conn, ~p"/")
    refute has_element?(home, "#home-archived")
    assert has_element?(home, "#home-ask-chief")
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
    # The button of a hidden sidebar carries the same number.
    assert has_element?(view, "#sidebar-count", ~r/^\s*#{waiting}\s*$/)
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

  # Pages that are held take no message, so all that comes meanwhile lies there before the
  # first of it arms a timer. However long this machine pauses, it is one burst.
  defp hold(views), do: for(view <- views, do: :ok = :sys.suspend(view.pid))

  # What a held page queries from its release until it shows `selector`.
  defp queries_until(view, selector) do
    queries(view, fn ->
      :ok = :sys.resume(view.pid)
      assert Ontic.RuntimeCase.eventually(fn -> has_element?(view, selector) end, 5_000)
    end)
  end

  # The next read of the threads for each of the pages `pids` stops after the query with `words`,
  # says `{:read, page, reader}` and goes on once its reader gets `:go`. Detach the id to hold no
  # more.
  defp hold_reads(pids, words) do
    test = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:ontic, :repo, :query],
      fn _, _, meta, _ ->
        page = Enum.find(pids, &(&1 in Process.get(:"$callers", [])))

        if page && meta.query =~ words do
          send(test, {:read, page, self()})

          receive do
            :go -> :ok
          after
            5_000 -> :ok
          end
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
    id
  end

  # The read the page has armed: its token and its timer.
  defp armed(view), do: :sys.get_state(view.pid).socket.private[:ontic_threads]

  # Runs a read that an earlier announcement armed while the page opened.
  defp settle(view) do
    with {token, _timer} <- armed(view) do
      send(view.pid, {:shell_threads, token})
      settle(view)
    end
  end

  @tag spec: ["ontic.web.shell.req.live_fields", "ontic.web.shell.req.attention_flow"]
  test "a working row stands in Recent in both lists and says Working", %{conn: conn} do
    s = ToolsHelpers.seed!()
    ToolsHelpers.session!(s.worker, %{kind: :worker, ticket_ref: "bw-calm"})
    row = "#thread-row-bw-calm"

    for {route, prefix} <- [{~p"/threads", "threads"}, {~p"/projects", "rail"}] do
      {:ok, view, _} = live(conn, route)
      render_async(view)

      recent = "##{prefix}-recent #{row}"
      assert has_element?(view, recent <> " [data-word]:not(.sr-only)", "Working")
      refute has_element?(view, "##{prefix}-working")
      refute has_element?(view, row <> " time")
    end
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

      for {view, prefix} <- [{desk, "rail"}, {phone, "threads"}] do
        assert has_element?(view, "##{prefix}-recent #thread-row-bw-7q2[data-presence=idle]")
        settle(view)
      end

      # bw-7q2 starts a turn from the phone: its record holds the status,
      # then the session announces it, three times in a burst here.
      Repo.update_all(from(x in Session, where: x.id == ^worker.id), set: [status: :running])

      hold([desk, phone])
      for _ <- 1..3, do: Presence.announce(worker)

      for view <- [desk, phone] do
        read = queries_until(view, "#thread-row-bw-7q2[data-presence=working]")

        # One read of the rows (the agents, the holds, the live children's
        # lines, the chats' and the workers' newest sessions, the live
        # helpers, the projects the agents lead [via subquery], their open
        # project threads, their newest sessions' turns and the workers'
        # rows), what stands under what (the threads, the workers, the helpers
        # that ended and when the owner last wrote), the handles of all the
        # workers that are in a swarm, the Workers count, the
        # thread groups, and the threads and chats that are put away.
        assert Map.delete(read, nil) == %{
                 "agents" => 2,
                 "holds" => 1,
                 "lines" => 1,
                 "session_inbox" => 1,
                 # One of these takes each session's newest turn with it.
                 "sessions" => 5,
                 "swarm_members" => 1,
                 "thread_groups" => 1,
                 "threads" => 3,
                 "workers" => 3
               }

        assert armed(view) == nil

        assert has_element?(
                 view,
                 "#thread-row-bw-7q2 [data-word]",
                 Presence.word(:working)
               )

        # A tick that is not the armed one reads nothing.
        assert queries(view, fn -> send(view.pid, {:shell_threads, make_ref()}) end) == %{}
      end

      assert has_element?(desk, "#rail-recent #thread-row-bw-7q2")
      assert has_element?(phone, "#threads-recent #thread-row-bw-7q2")
    end

    @tag spec: "ontic.web.shell.req.live_rail"
    test "a page is sent only the rows that changed", %{conn: conn} do
      ToolsHelpers.seed!()
      pm = Agents.get("triage-pm")

      [one, two, three] =
        for title <- ["First crate", "Second crate", "Third crate"] do
          {:ok, thread} = Threads.create_standalone(%{agent: pm, title: title}, by: :owner)
          thread
        end

      {:ok, desk, _html} = live(conn, ~p"/chat/#{one.id}")
      {:ok, phone, _html} = live(conn, ~p"/threads")
      for view <- [desk, phone], do: render_async(view)
      for view <- [desk, phone], do: settle(view)
      for view <- [desk, phone], do: assert(has_element?(view, "#thread-row-#{three.id}"))

      refresh = fn view ->
        send(view.pid, {:thread_changed, {:thread, two.id}})
        _ = :sys.get_state(view.pid)
        settle(view)
      end

      for view <- [desk, phone] do
        same = sent(view, fn -> refresh.(view) end)
        for title <- ["First crate", "Second crate", "Third crate"], do: refute(same =~ title)
      end

      Repo.update_all(from(t in Threads.Thread, where: t.id == ^two.id),
        set: [title: "Moved box"]
      )

      for view <- [desk, phone] do
        changed = sent(view, fn -> refresh.(view) end)
        assert changed =~ "Moved box"
        refute changed =~ "First crate"
        refute changed =~ "Third crate"
        assert has_element?(view, "#thread-row-#{two.id}", "Moved box")
      end

      # The row they left and the one they opened.
      opened = sent(desk, fn -> render_patch(desk, ~p"/chat/#{three.id}") end)
      assert opened =~ "thread-row-#{one.id}"
      refute opened =~ "thread-row-#{two.id}"
      assert has_element?(desk, "#thread-row-#{three.id}[aria-current=page]")
      refute has_element?(desk, "#thread-row-#{one.id}[aria-current]")
    end

    @tag spec: "ontic.web.shell.req.live_rail"
    test "Home sends its list again only when something in it changed", %{conn: conn} do
      ToolsHelpers.seed!()
      {:ok, home, _html} = live(conn, ~p"/")
      render_async(home)
      settle(home)
      assert has_element?(home, "#waiting-index > [id^=waiting-row-]")

      for message <- [:home_agents_changed, :fleet_refreshed] do
        quiet = sent(home, fn -> send(home.pid, message) end)
        refute quiet =~ "waiting-row-"
      end

      tapped = sent(home, fn -> render_click(home, "att_group_by", %{"by" => "project"}) end)
      assert tapped =~ "waiting-row-"
    end

    @tag spec: "ontic.web.shell.req.row_select"
    test "a tick in Select mode sends only its own row", %{conn: conn} do
      ToolsHelpers.seed!()
      pm = Agents.get("triage-pm")

      [one, two] =
        for title <- ["First crate", "Second crate"] do
          {:ok, thread} = Threads.create_standalone(%{agent: pm, title: title}, by: :owner)
          thread
        end

      {:ok, desk, _html} = live(conn, ~p"/chat/#{one.id}")
      {:ok, phone, _html} = live(conn, ~p"/threads")
      for view <- [desk, phone], do: render_async(view)
      for view <- [desk, phone], do: settle(view)

      for {view, toggle} <- [{desk, "#rail-select"}, {phone, "#threads-select"}] do
        view |> element(toggle) |> render_click()
        pick = "#thread-row-#{two.id}-pick"

        for picked? <- [true, false] do
          ticked = sent(view, fn -> view |> element(pick) |> render_click() end)
          assert ticked =~ "thread-row-#{two.id}"
          refute ticked =~ "thread-row-#{one.id}"
          assert has_element?(view, pick <> "[checked]") == picked?
        end
      end
    end

    @tag spec: "ontic.web.shell.req.unread_dot"
    test "a reply that ends while the threads are read shows its dot on every open page", %{
      conn: conn
    } do
      ToolsHelpers.seed!()
      pm = Agents.get("triage-pm")

      [one, two] =
        for title <- ["First crate", "Second crate"] do
          {:ok, thread} = Threads.create_standalone(%{agent: pm, title: title}, by: :owner)
          thread
        end

      now = DateTime.utc_now()
      visit = DateTime.add(now, -10, :minute)

      session =
        ToolsHelpers.session!(pm, %{status: :idle, turn: 0, thread_id: two.id})
        |> Ecto.Changeset.change(last_visit_at: visit)
        |> Repo.update!()

      Ontic.TestEnv.put(:shell_cache_enabled, true)
      {:ok, home, _html} = live(conn, ~p"/")
      {:ok, chat, _html} = live(conn, ~p"/chat/#{one.id}")
      dot = "#thread-row-#{two.id}-unread"

      for view <- [home, chat] do
        render_async(view)
        refute has_element?(view, dot)
      end

      # Each page's next read stops once it knows the last turns, before the reply is there.
      pids = [home.pid, chat.pid]
      id = hold_reads(pids, ~s("stop_reason"))
      for pid <- pids, do: send(pid, {:thread_changed, {:thread, two.id}})
      readers = for pid <- pids, do: assert_receive({:read, ^pid, _reader}, 5_000)

      Repo.insert!(%Ontic.Sessions.Turn{
        session_id: session.id,
        seq: 1,
        by: :owner,
        started_at: DateTime.add(now, -2, :minute),
        ended_at: DateTime.add(now, -1, :minute)
      })

      for pid <- pids do
        send(pid, {:thread_changed, {:thread, two.id}})
        _ = :sys.get_state(pid)
      end

      :telemetry.detach(id)
      for {:read, _page, reader} <- readers, do: send(reader, :go)

      for view <- [home, chat],
          do: assert(Ontic.RuntimeCase.eventually(fn -> has_element?(view, dot) end, 5_000))
    end

    @tag spec: "ontic.web.shell.req.live_rail"
    test "Home takes Your agents from the sidebar's read and reads no thread itself", %{
      conn: conn
    } do
      ToolsHelpers.seed!()
      {:ok, home, _html} = live(conn, ~p"/")
      render_async(home)
      settle(home)
      read = queries(home, fn -> send(home.pid, :home_agents_changed) end)
      for source <- ~w(holds sessions threads), do: refute(is_map_key(read, source))
    end

    @tag spec: "ontic.web.shell.req.live_rail"
    test "a new focus draws the threads of the last read, and one that changed since follows", %{
      conn: conn
    } do
      ToolsHelpers.seed!()
      pm = Agents.get("triage-pm")
      {:ok, thread} = Threads.create_standalone(%{agent: pm, title: "First crate"}, by: :owner)
      previous = OnticWeb.DomainFocus.get()
      on_exit(fn -> OnticWeb.DomainFocus.set(previous) end)
      OnticWeb.DomainFocus.set(:all)

      Ontic.TestEnv.put(:shell_cache_enabled, true)
      OnticWeb.ShellCache.read_threads()
      {:ok, view, _html} = live(conn, ~p"/usage")
      render_async(view)
      row = "#thread-row-#{thread.id}"
      assert has_element?(view, row, "First crate")

      # The page is not told, but the last read is known to be out of date.
      Repo.update_all(from(t in Threads.Thread, where: t.id == ^thread.id),
        set: [title: "Moved box"]
      )

      OnticWeb.ShellCache.invalidate()

      # The next read begins 200 ms after the focus, and could end before the page is looked at.
      pid = view.pid
      id = hold_reads([pid], ~s("lines"))
      read = queries(view, fn -> OnticWeb.DomainFocus.set(:work) end)
      for source <- ~w(holds lines), do: refute(is_map_key(read, source))
      assert has_element?(view, row, "First crate")

      assert_receive {:read, ^pid, reader}, 5_000
      :telemetry.detach(id)
      send(reader, :go)

      assert Ontic.RuntimeCase.eventually(
               fn -> has_element?(view, row, "Moved box") end,
               5_000
             )
    end

    # Everything the view's process sends to the browser while `fun` runs.
    defp sent(view, fun) do
      :erlang.trace(view.pid, true, [:send])
      fun.()
      _ = :sys.get_state(view.pid)
      _ = :sys.get_state(view.pid)
      :erlang.trace(view.pid, false, [:send])
      ref = :erlang.trace_delivered(view.pid)
      pid = view.pid
      assert_receive {:trace_delivered, ^pid, ^ref}
      traced([])
    end

    defp traced(acc) do
      receive do
        {:trace, _, :send, %type{payload: payload}, _}
        when type in [Phoenix.Socket.Message, Phoenix.Socket.Reply] ->
          traced([inspect(payload, limit: :infinity, printable_limit: :infinity) | acc])

        {:trace, _, :send, _other, _} ->
          traced(acc)
      after
        0 -> Enum.join(acc)
      end
    end

    @tag spec: "ontic.web.shell.req.phone_side"
    test "the toolbar has the button that brings the threads back on a phone's side", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, "/")

      assert has_element?(
               view,
               "#rail-toolbar #rail-open.hidden\\![aria-controls=rail][aria-expanded=false]"
             )
    end

    @tag spec: "ontic.web.shell.req.hide_sidebar"
    test "one button for the sidebar stands before main, in one place on every page, and not on the phone",
         %{conn: conn} do
      for path <- ["/", "/workers", "/settings"] do
        {:ok, view, _html} = live(conn, path)

        assert has_element?(
                 view,
                 "#page-column #sidebar-toggle.max-desk\\:hidden.phone-side\\:hidden[phx-hook$='.Sidebar'][aria-label='Hide sidebar']"
               )

        refute has_element?(view, "#main #sidebar-toggle")
      end
    end

    @tag spec: ["ontic.web.shell.req.inbox", "ontic.web.shell.req.rail_width"]
    test "workers stand among the chats by what they need, with no pane of their own", %{
      conn: conn
    } do
      s = ToolsHelpers.seed!()
      {:ok, view, _html} = live(conn, ~p"/workers")
      assert has_element?(view, "#rail.\\@container > #rail-width-handle[role=separator]")
      assert has_element?(view, "#rail-width-handle[aria-orientation=vertical][tabindex='0']")

      # The rail's own bounds: 260 to 480 px on the layout-side token.
      assert has_element?(
               view,
               "#rail-width-handle[data-resize-target=rail][data-min='260'][data-max='480']" <>
                 "[data-var='--o-layout-side'][data-key='ontic:rail-width']"
             )

      running = ToolsHelpers.session!(s.worker, %{kind: :worker, ticket_ref: "bw-7q2"})

      for {ref, hours} <- [{"bw-9zz", 1}, {"bw-old", 72}] do
        ToolsHelpers.session!(s.worker, %{
          kind: :worker,
          ticket_ref: ref,
          status: :ended,
          end_reason: :crashed,
          ended_at: DateTime.add(DateTime.utc_now(), -hours, :hour)
        })
      end

      ToolsHelpers.session!(s.worker, %{kind: :worker, ticket_ref: "bw-3ii", status: :idle})

      Presence.announce(running)
      {token, _timer} = armed(view)
      send(view.pid, {:shell_threads, token})
      _ = :sys.get_state(view.pid)

      assert has_element?(view, "#rail-needs-you #thread-row-bw-9zz")
      # The one stuck for three days still needs them.
      assert has_element?(view, "#rail-needs-you #thread-row-bw-old-dismiss")
      assert has_element?(view, "#rail-recent #thread-row-bw-7q2")
      assert has_element?(view, "#rail-recent #thread-row-bw-3ii")
      refute has_element?(view, "#rail-fleet")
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
      assert has_element?(view, "#rail-quiet #thread-row-triage-pm")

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

      # New rows bring the Workers count, the thread groups and how many
      # threads and chats are put away, one read each.
      assert rows == %{"workers" => 1, "thread_groups" => 1, "threads" => 1, "agents" => 1}
      assert has_element?(view, "#rail-quiet #thread-row-bw-7q2")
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

      assert has_element?(view, "#rail #nav-home", "Home")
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
               ~w(/projects /workers /prs /artifacts /schedules /tickets /agents /evals /memory)

      for label <- [
            "Projects",
            "Workers",
            "Pull requests",
            "Artifacts",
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

      hold([view])
      pin.(true)
      pin.(true)
      read = queries_until(view, "#rail-projects #nav-projects-cedar[href='/projects/cedar']")
      # One read of the pinned projects. The threads' own tick can fall in the same time.
      assert read["projects"] == 1
      assert :sys.get_state(view.pid).socket.private[:ontic_projects] == nil

      pin.(false)

      assert Ontic.RuntimeCase.eventually(
               fn -> not has_element?(view, "#nav-projects-cedar") end,
               5_000
             )

      assert has_element?(view, "#nav-projects-triage")
    end
  end
end
