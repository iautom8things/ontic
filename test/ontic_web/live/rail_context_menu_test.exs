Code.require_file("../../ontic/workers/helpers.exs", __DIR__)

defmodule OnticWeb.RailContextMenuTest do
  # A rail row's context menu (stage CTXMENU1): the menu at the pointer,
  # Copy, Pin, Mark unread and read, Settle and Archive with Undo, the
  # group page, Hand off, and nothing for it in the rail at rest.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]
  import Ontic.WorkersHelpers, only: [insert_worker!: 1, worker_session!: 2]

  alias Ontic.{Agents, Repo, Sessions, ThreadGroups, Threads, ToolsHelpers}
  alias Ontic.Agents.Presence
  alias Ontic.Sessions.Turn
  alias OnticWeb.Live.Shell
  alias OnticWeb.{RailMenu, RailTriage}

  setup :register_and_log_in_owner

  setup do
    owner = self()
    s = ToolsHelpers.seed!()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

    {:ok, thread} =
      Threads.create(s.triage, %{title: "Fix login #{System.unique_integer([:positive])}"},
        by: :owner
      )

    %{s: s, thread: thread}
  end

  @tag spec: ["ontic.web.shell.req.context_menus", "ontic.web.shell.req.rail_menu"]
  test "a right click on a project thread's row opens its menu and Pin, Settle, and Archive act with Undo",
       %{conn: conn, thread: thread} do
    view = page(conn, "/projects")
    row = "thread-row-" <> thread.id
    refute has_element?(view, "#rail-ctx-menu")

    open_menu(view, row, 300, 420)
    assert has_element?(view, "#rail-ctx-menu[phx-hook$=Overlay][data-x='300'][data-y='420']")
    assert has_element?(view, "#rail-ctx-menu[data-opener='#{row}']")
    assert has_element?(view, "#rail-ctx-menu-menu[role=menu].bg-raised.border-edge.layer-menu")

    assert has_element?(
             view,
             "#rail-ctx-copy-id[data-copy-menu='#{thread.id}']",
             "Copy thread ID"
           )

    assert has_element?(
             view,
             "#rail-ctx-copy-link[data-copy-here][data-copy-menu='/chat/#{thread.id}']"
           )

    for id <- ~w(rename pin settle hour tomorrow monday snooze-at archive move group new),
        do: assert(has_element?(view, "#rail-ctx-#{id}"), id)

    refute has_element?(view, "#rail-ctx-handoff")

    refute has_element?(view, "##{row} [data-pinned]")
    view |> element("#rail-ctx-pin") |> render_click()
    assert Repo.reload!(thread).pinned_at
    refute has_element?(view, "#rail-ctx-menu")
    assert eventually(fn -> has_element?(view, "##{row} [data-pinned]", "Pinned") end, 2_000)

    open_menu(view, row)
    assert has_element?(view, "#rail-ctx-unpin", "Unpin")

    view |> element("#rail-ctx-settle") |> render_click()
    assert Repo.reload!(thread).settled_at
    assert has_element?(view, "#toast-info", "Settled “#{thread.title}”.")
    view |> element("#toast-info-undo") |> render_click()
    refute Repo.reload!(thread).settled_at
    refute has_element?(view, "#toast-info")

    open_menu(view, row)
    view |> element("#rail-ctx-archive") |> render_click()
    assert Repo.reload!(thread).archived_at
    assert has_element?(view, "#toast-info", "Archived this thread.")
    view |> element("#toast-info-undo[phx-value-id='#{thread.id}']") |> render_click()
    refute Repo.reload!(thread).archived_at

    open_menu(view, row)
    view |> with_target("#rail") |> render_hook("ctx_close", %{})
    refute has_element?(view, "#rail-ctx-menu")
  end

  @tag spec: ["ontic.web.shell.req.row_quick", "ontic.web.shell.req.thread_pins"]
  test "a row's own buttons pin, snooze and archive it, and archive asks first",
       %{conn: conn, s: s, thread: thread} do
    view = page(conn, "/projects")
    row = "thread-row-" <> thread.id
    # The browser puts the buttons there and sends what a click on one means.
    offers = &"##{row} ~ #quick-#{row}.o-row-quick[data-offers='#{&1}']"
    click = &(view |> with_target("#rail") |> render_hook("ctx_row", %{"row" => row, "do" => &1}))

    for act <- ~w(pin unpin snooze archive),
        do:
          assert(has_element?(view, "#rail-quick[phx-hook$=RowQuick] button[data-quick=#{act}]"))

    assert has_element?(view, offers.("pin snooze archive"))
    click.("pin")
    assert_push_event(view, "rail-pinned", %{id: ^row})
    assert %{pinned_at: %DateTime{} = at} = Repo.reload!(thread)
    tick(view)
    assert has_element?(view, "#rail-pins " <> offers.("unpin snooze archive"))

    # Snooze opens its own page of the row's menu, under the button.
    assert has_element?(view, "#rail-quick [data-quick=snooze][data-menu-page=snooze]")

    from = %{"row" => row, "page" => "snooze", "opener" => "quick-snooze-" <> row, "up" => 90}
    view |> with_target("#rail") |> render_hook("ctx_open", from)
    assert has_element?(view, "#rail-ctx-menu[data-opener='quick-snooze-#{row}'][data-up='90']")
    refute has_element?(view, "#rail-ctx-settle")
    view |> element("#rail-ctx-hour", "In 1 hour") |> render_click()
    assert %{snoozed_until: %DateTime{}, pinned_at: ^at} = Repo.reload!(thread)
    view |> element("#toast-info-undo") |> render_click()
    assert %{snoozed_until: nil, pinned_at: ^at} = Repo.reload!(thread)
    tick(view)

    click.("archive")
    assert has_element?(view, "#rail-ctx-archive-form", thread.title)
    refute Repo.reload!(thread).archived_at
    view |> element("#rail-ctx-cancel") |> render_click()
    refute has_element?(view, "#rail-ctx-sheet")

    click.("archive")
    view |> element("#rail-ctx-archive-form") |> render_submit()
    assert Repo.reload!(thread).archived_at
    refute has_element?(view, "#rail-ctx-sheet")
    view |> element("#toast-info-undo") |> render_click()
    refute Repo.reload!(thread).archived_at

    # Desktop sidebar rows do not carry phone swipe actions.
    refute has_element?(view, "#rail-scroll[data-swipe-list]")
    refute has_element?(view, "#rail-scroll [data-swipe-row]")

    # An agent's own chat has no archive, Select mode has its checkbox, and /threads its dots.
    assert has_element?(view, "#quick-thread-row-#{s.pm.slug}[data-offers='pin snooze']")
    view |> element("#rail-select") |> render_click()
    refute has_element?(view, ".o-row-quick")
    refute conn |> page("/threads") |> has_element?(".o-row-quick")
  end

  @tag spec: "ontic.web.shell.req.row_quick"
  test "a button of a row that is gone does nothing" do
    assigns = %{__changed__: %{}, threads: %{}, settled: nil, nav_active: nil, ctx_menu: nil}
    socket = %Phoenix.LiveView.Socket{assigns: assigns}

    for act <- ~w(pin unpin archive) do
      gone = %{"row" => "thread-row-#{Ecto.UUID.generate()}", "do" => act}
      assert RailMenu.handle("ctx_row", gone, socket) == socket
    end
  end

  @tag spec: "ontic.web.shell.req.row_quick"
  test "a row offers only what it can do now" do
    rest = %{slug: "a", key: "thread:a", presence: :idle, works_below?: false}
    offers = &RailTriage.quick_for(Map.merge(rest, &1))

    assert offers.(%{}) == [:pin, :snooze, :archive]
    assert offers.(%{pinned?: true, key: "chat:a"}) == [:unpin, :snooze]
    assert offers.(%{presence: :working}) == [:pin]
    assert offers.(%{presence: :waiting}) == [:pin]
    assert offers.(%{works_below?: true}) == [:pin]
    assert offers.(%{ref: "bw-1", key: "worker:bw-1"}) == [:pin]
    # These have buttons of their own, or nothing to pin.
    assert offers.(%{presence: :stuck}) == []
    assert offers.(%{tuck: :snoozed}) == []
    assert offers.(%{slug: "plain", key: "chat:p"}) == []

    there = %{instance: "annex", key: "annex:thread:a", pins?: true, acts?: true, thread?: true}
    assert offers.(there) == [:pin, :snooze, :archive]
    assert offers.(%{there | thread?: false}) == [:pin, :snooze]
    assert offers.(%{there | pins?: false}) == []
    assert offers.(Map.put(there, :offline, true)) == []
  end

  @tag spec: "ontic.web.threads.req.row_dots"
  test "on /threads the dots open the same menu, with Undo and no Stop", %{
    conn: conn,
    s: s,
    thread: thread
  } do
    ToolsHelpers.session!(s.pm, %{
      status: :ended,
      end_reason: :crashed,
      ended_at: DateTime.utc_now()
    })

    view = page(conn, "/threads")
    render_async(view)
    row = "thread-row-" <> thread.id

    assert has_element?(view, "#threads-menus[phx-hook$=RowMenu] ##{row}")
    refute has_element?(view, "#threads-menus[data-tap-only]")
    assert has_element?(view, "##{row}-menu[data-row-menu='#{row}'][aria-haspopup=menu]")

    # A row with its own buttons has no room for the dots, and the sidebar has none.
    assert has_element?(view, "#thread-row-#{s.pm.slug}-dismiss")
    refute has_element?(view, "#thread-row-#{s.pm.slug}-menu")
    refute conn |> page("/projects") |> has_element?("##{row}-menu")

    # A checkbox stands on the rows in Select mode, so the dots go until it ends.
    view |> element("#threads-select") |> render_click()
    refute has_element?(view, "##{row}-menu")
    view |> element("#threads-select") |> render_click()
    assert has_element?(view, "##{row}-menu")

    # Phone thread rows carry swipe actions for row_swipe.js and support immediate archive with Undo.
    assert has_element?(
             view,
             "#threads-list[data-swipe-list=threads] .o-triage-row[data-swipe-row='#{row}'][data-swipe-right*='pin'][data-swipe-left*='archive']"
           )

    view |> render_hook("ctx_row", %{"row" => row, "do" => "archive", "immediate" => true})
    assert Ontic.Threads.get(thread.id).archived_at != nil
    assert has_element?(view, "#toast-info-undo")

    view |> element("#toast-info-undo") |> render_click()
    assert Ontic.Threads.get(thread.id).archived_at == nil

    open = fn ->
      view |> with_target("#threads-menus") |> render_hook("ctx_open", %{"row" => row})
    end

    open.()

    for id <- ~w(rename pin settle hour tomorrow monday snooze-at archive move group new),
        do: assert(has_element?(view, "#rail-ctx-#{id}"), id)

    refute has_element?(view, "#rail-ctx-menu", "Stop")

    view |> element("#rail-ctx-settle") |> render_click()
    assert Repo.reload!(thread).settled_at
    refute has_element?(view, "#rail-ctx-menu")
    view |> element("#toast-info-undo") |> render_click()
    refute Repo.reload!(thread).settled_at

    open.()
    view |> element("#rail-ctx-rename") |> render_click()
    view |> form("#rail-ctx-rename-form", %{"title" => "Fix the login page"}) |> render_submit()
    refute has_element?(view, "#rail-ctx-rename-form")
    assert eventually(fn -> has_element?(view, "##{row}", "Fix the login page") end, 2_000)
  end

  @tag spec: "ontic.web.shell.req.rail_menu"
  test "Add to group files threads and Move to project files standalone threads", %{
    conn: conn,
    s: s,
    thread: thread
  } do
    {:ok, loose} = Threads.create_standalone(%{title: "Loose notes"}, by: :owner)
    view = page(conn, "/projects")

    open_menu(view, "thread-row-" <> thread.id)
    view |> element("#rail-ctx-group") |> render_click()
    assert has_element?(view, "#rail-ctx-menu[data-key=group]")
    assert has_element?(view, "#rail-ctx-group-new", "New group")
    view |> element("#rail-ctx-group-new") |> render_click()
    assert ThreadGroups.group_of({:thread, thread.id})

    open_menu(view, "thread-row-" <> loose.id)
    assert has_element?(view, "#rail-ctx-move", "Move to project")
    refute has_element?(view, "#rail-ctx-new")
    view |> element("#rail-ctx-move") |> render_click()
    assert has_element?(view, "#rail-ctx-project-none[aria-checked=true]")
    view |> element("#rail-ctx-project-#{s.triage.id}") |> render_click()
    assert eventually(fn -> Repo.reload!(loose).project_id == s.triage.id end, 2_000)
  end

  @tag spec: "ontic.web.shell.req.mark_unread"
  test "Mark unread lights a read chat's row, and Mark read clears it at the turn's end", %{
    conn: conn
  } do
    agent = agent!()
    session = ToolsHelpers.session!(agent, %{status: :idle})
    ended = DateTime.add(DateTime.utc_now(), -60, :second)
    finish!(session, ended)
    Sessions.visit(agent, ended)

    view = page(conn, "/projects")
    open_menu(view, "thread-row-" <> agent.slug)
    refute has_element?(view, "#rail-ctx-read")
    view |> element("#rail-ctx-unread") |> render_click()

    assert unread?(agent)
    assert Repo.reload!(session).last_visit_at == ended

    # The rail reads its rows again on the Shell's next tick.
    assert eventually(
             fn ->
               open_menu(view, "thread-row-" <> agent.slug)
               has_element?(view, "#rail-ctx-read")
             end,
             2_000
           )

    view |> element("#rail-ctx-read") |> render_click()

    refute unread?(agent)
    assert Repo.reload!(session).last_visit_at == ended
  end

  @tag spec: "ontic.web.shell.req.thread_pins"
  test "a pinned thread leads its section and never leaves it", %{s: s, thread: thread} do
    {:ok, older} = Threads.create(s.triage, %{title: "Older"}, by: :owner)
    {:ok, _pinned} = Threads.pin(older)

    rows = Presence.threads(Agents.list())
    assert %{pinned?: true} = Enum.find(rows, &(&1.slug == older.id))
    assert %{pinned?: false} = Enum.find(rows, &(&1.slug == thread.id))

    # The owner's own threads stand on top, a pinned one first.
    assert [first, second | _] = quiet_rows()
    assert {first, second} == {older.id, thread.id}

    now = DateTime.utc_now()
    newest = %{slug: "a", presence: :stuck, last_active_at: now}

    pinned = %{
      slug: "b",
      presence: :waiting,
      pinned?: true,
      last_active_at: DateTime.add(now, -60)
    }

    assert Shell.order("needs-you", [newest, pinned]) == [pinned, newest]

    quiet = %{slug: "c", presence: :idle, unread?: true, last_active_at: now}
    kept = %{slug: "d", presence: :off, pinned?: true, last_active_at: DateTime.add(now, -60)}
    assert Shell.order("quiet", [quiet, kept]) == [kept, quiet]

    {:ok, _unpinned} = Threads.unpin(Repo.reload!(older))
    refute Enum.find(Presence.threads(Agents.list()), &(&1.slug == older.id)).pinned?
  end

  @tag spec: ["ontic.web.shell.req.thread_pins", "ontic.web.shell.req.rail_menu"]
  test "an agent's own chat pins and unpins from its menu", %{conn: conn, s: s} do
    row = "thread-row-" <> s.pm.slug
    view = page(conn, "/projects")

    # The chief of staff's chat is one like any other.
    open_menu(view, "thread-row-chief-of-staff")
    view |> element("#rail-ctx-pin") |> render_click()
    assert Repo.reload!(chief = Agents.get("chief-of-staff")).pinned_at
    tick(view)
    assert has_element?(view, "#thread-row-chief-of-staff [data-pinned]")
    {:ok, _chief} = Agents.unpin(chief)

    open_menu(view, row)
    assert has_element?(view, "#rail-ctx-pin", "Pin to top")
    refute has_element?(view, "#rail-ctx-rename")
    view |> element("#rail-ctx-pin") |> render_click()
    assert Repo.reload!(s.pm).pinned_at
    tick(view)
    assert has_element?(view, "##{row} [data-pinned]", "Pinned")
    assert hd(Shell.threads()["quiet"]).slug == s.pm.slug

    # The mark in a pinned row's tree sends the browser up to it.
    view |> with_target("#rail") |> render_hook("go_to_pin", %{"dom" => row})
    assert_push_event(view, "rail-pin", %{id: ^row})

    threads = page(conn, "/threads")

    # The page loads its list after it connects.
    pinned = "#threads-pins ##{row} [data-pinned]"
    assert eventually(fn -> has_element?(threads, pinned) end, 5_000)

    open_menu(view, row)
    refute has_element?(view, "#rail-ctx-pin")
    view |> element("#rail-ctx-unpin", "Unpin") |> render_click()
    refute Repo.reload!(s.pm).pinned_at
    tick(view)
    refute has_element?(view, "##{row} [data-pinned]")
    view |> element("#toast-info-undo") |> render_click()
    assert Repo.reload!(s.pm).pinned_at
  end

  @tag spec: ["ontic.web.shell.req.thread_pins", "ontic.web.shell.req.keyboard_actions"]
  test "the palette and p pin the open thread or worker, and nothing elsewhere", %{
    conn: conn,
    s: s,
    thread: thread
  } do
    ref = "bw-pin#{System.unique_integer([:positive])}"
    session = worker_session!(ref, %{project_id: s.triage.id})

    insert_worker!(%{
      ticket_ref: ref,
      title: "Finished work",
      repo: "/tmp/triage",
      worktree: "/tmp/triage-#{ref}",
      domain: :work,
      project_id: s.triage.id,
      status: :started,
      session_id: session.id
    })

    for {slug, read} <- [
          {thread.id, fn -> Repo.reload!(thread) end},
          {s.pm.slug, fn -> Repo.reload!(s.pm) end},
          {ref, fn -> Ontic.Workers.get(ref) end}
        ] do
      view = page(conn, "/chat/" <> slug)
      assert has_element?(view, "#palette button", "Pin to top"), slug

      # The key and the palette's row press the same button.
      view |> element("#rail-pin-open") |> render_click()
      assert %DateTime{} = read.().pinned_at
      assert has_element?(view, "#toast-info-undo")
      tick(view)
      assert has_element?(view, "#palette button", "Unpin"), slug
      refute has_element?(view, "#palette button", "Pin to top")
      # Who types pin finds Unpin too.
      assert has_element?(view, "#palette [data-verbs='pin'] button", "Unpin")

      view |> element("#rail-pin-open") |> render_click()
      refute read.().pinned_at
    end

    view = page(conn, "/projects")
    refute has_element?(view, "#rail-pin-open")
    refute has_element?(view, "#palette button", "Pin to top")
    assert has_element?(view, "#shortcuts dt", "Pin or unpin the open thread")
  end

  defp tick(view) do
    _ = render(view)

    with {token, _timer} <- :sys.get_state(view.pid).socket.private[:ontic_threads],
         do: send(view.pid, {:shell_threads, token})

    _ = :sys.get_state(view.pid)
    render(view)
  end

  defp quiet_rows, do: for(row <- Shell.threads()["quiet"], row[:thread_id], do: row.slug)

  defp open_menu(view, row, x \\ 120, y \\ 200) do
    view |> with_target("#rail") |> render_hook("ctx_open", %{"row" => row, "x" => x, "y" => y})
  end

  defp unread?(agent),
    do: Enum.find(Presence.threads([Agents.get(agent.id)]), &(&1.slug == agent.slug)).unread?

  defp agent! do
    u = System.unique_integer([:positive])

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "ctx-#{u}",
        name: "Ctx #{u}",
        kind: :chat,
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :ask
      })

    agent
  end

  defp finish!(session, at) do
    Repo.update_all(from(t in Turn, where: t.session_id == ^session.id and is_nil(t.ended_at)),
      set: [ended_at: at]
    )
  end

  defp page(conn, path) do
    {:ok, view, _html} = live(conn, path)
    view
  end
end
