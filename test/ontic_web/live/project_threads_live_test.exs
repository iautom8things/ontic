defmodule OnticWeb.ProjectThreadsLiveTest do
  # Project threads in the UI (stage MT2): the project page's Threads list
  # and New thread, the thread page at /chat/<thread id>, the rail rows
  # under the PM, the session reader and the palette.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{Agents, FakeHarness, Repo, Runtime, Threads}
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread, as: ThreadRecord

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    seeded = Ontic.ToolsHelpers.seed!()
    fake = FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    %{s: seeded, log: fake.log}
  end

  defp thread!(project, attrs) do
    {:ok, thread} = Threads.create(project, attrs, by: :owner)
    thread
  end

  defp page(conn, path) do
    {:ok, view, _html} = live(conn, path)

    assert eventually(
             fn -> :sys.get_state(view.pid).socket.assigns[:loading_history] == nil end,
             5_000
           )

    view
  end

  defp sessions(thread_id),
    do: Repo.aggregate(from(s in Session, where: s.thread_id == ^thread_id), :count)

  defp current(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#rail [aria-current=page]")
    |> LazyHTML.attribute("id")
  end

  @tag spec: [
         "ontic.web.project.req.threads",
         "ontic.runtime.session.req.project_threads",
         "ontic.web.threads.req.permission_toggle"
       ]
  test "a new starter Codex thread takes its PM's permission, and a switch to Codex keeps Run free",
       %{conn: conn} do
    %{agent: pm, project: project} = Ontic.RuntimeCase.env_pm!()
    {:ok, project} = Ontic.Projects.update(:owner, project, %{lead_agent_id: pm.id})
    {:ok, %{version: before}} = Agents.update(:owner, pm, %{permission: :run_free}, pm.version)
    assert %{harness: :claude, permission: :run_free} = before

    Ontic.TestEnv.put(Ontic.Instances.Config,
      seed_set: :starter,
      enabled_harnesses: [:claude, :codex]
    )

    {:ok, picker, _} = live(conn, ~p"/projects/#{project.slug}")
    render_async(picker)
    picker |> element("#new-thread") |> render_click()

    assert {:error, {:live_redirect, %{to: "/chat/" <> id}}} =
             picker |> element("#new-thread-codex-personal") |> render_click()

    assert %ThreadRecord{harness: :codex, permission: :run_free} = Threads.get(id)
    assert sessions(id) == 0

    assert %{permission: :run_free} = claude = thread!(project, %{})
    view = page(conn, "/chat/" <> claude.id)
    render_click(view, "pick_harness", %{"pair" => "codex:personal"})
    assert %ThreadRecord{harness: :codex, permission: :run_free} = Threads.get(claude.id)
    assert has_element?(view, "#permission-switch[aria-checked=true]:not([disabled])")
    assert Agents.current_version(Agents.get(pm.id)).id == before.id

    {:ok, _} = Agents.update(:owner, pm.slug, %{permission: :ask}, before.n)
    assert %{permission: :ask} = thread!(Ontic.Repo.reload!(project), %{harness: :codex})
  end

  @tag spec: ["ontic.web.project.req.threads", "ontic.web.project.scn.new_thread"]
  test "New thread opens a Claude and a Codex thread with no session, and the page lists them apart from the PM's chat",
       %{conn: conn, s: s} do
    {:ok, view, _html} = live(conn, ~p"/projects/triage")
    render_async(view)
    refute has_element?(view, "#project-threads")
    refute has_element?(view, "#new-thread-sheet")

    [claude, _codex] =
      ids =
      for harness <- ~w(claude codex) do
        {:ok, view, _html} = live(conn, ~p"/projects/triage")
        render_async(view)
        view |> element("#new-thread") |> render_click()
        assert has_element?(view, "#new-thread-sheet #new-thread-#{harness}-work")

        {:error, {:live_redirect, %{to: "/chat/" <> id}}} =
          view |> element("#new-thread-#{harness}-work") |> render_click()

        assert %ThreadRecord{harness: picked, archived_at: nil} = Threads.get(id)
        assert Atom.to_string(picked) == harness
        assert sessions(id) == 0
        id
      end

    {:ok, view, _html} = live(conn, ~p"/projects/triage")
    render_async(view)
    assert has_element?(view, "#chat-lead[href='/chat/triage-pm']")

    for id <- ids do
      assert has_element?(view, "#project-threads #project-thread-#{id}[href='/chat/#{id}']")
    end

    refute has_element?(view, "#project-threads a[href='/chat/triage-pm']")
    refute has_element?(view, "#project-threads-archived")

    {:ok, _archived} = Threads.archive(Threads.get(claude))
    {:ok, view, _html} = live(conn, ~p"/projects/triage")
    render_async(view)
    refute has_element?(view, "#project-threads-open #project-thread-#{claude}")
    assert has_element?(view, "#project-threads-archived", "Show 1 archived")
    view |> element("#project-threads-archived") |> render_click()
    assert has_element?(view, "#project-threads-archived-list #project-thread-#{claude}")

    assert Repo.aggregate(from(t in ThreadRecord, where: t.project_id == ^s.triage.id), :count) ==
             2
  end

  @tag spec: [
         "ontic.web.threads.req.project_thread_page",
         "ontic.web.threads.req.image_attachments"
       ]
  test "an image added before the thread's first turn sends with it", %{conn: conn, s: s} do
    thread = thread!(s.triage, %{harness: :claude, profile: "work"})
    view = page(conn, "/chat/" <> thread.id)

    bytes =
      Base.decode64!(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aCioAAAAASUVORK5CYII="
      )

    upload =
      file_input(view, "#composer-image-upload", :images, [
        %{name: "test.png", content: bytes, type: "image/png", last_modified: 1}
      ])

    render_upload(upload, "test.png")
    assert has_element?(view, "#composer-images img")

    view
    |> element("#composer")
    |> render_hook("send", %{"text" => "What is this?", "message_id" => "pre-turn"})

    assert eventually(fn -> Runtime.lookup({:thread, thread.id}) != nil end, 5_000)
    id = Runtime.lookup({:thread, thread.id})

    assert eventually(
             fn ->
               Repo.get_by(Ontic.Runtime.Inbox.Row, session_id: id, message_id: "pre-turn")
             end,
             5_000
           )

    row = Repo.get_by!(Ontic.Runtime.Inbox.Row, session_id: id, message_id: "pre-turn")
    assert [%{id: image_id}] = Ontic.Runtime.Inbox.Row.images(row.attachments)
    assert {:ok, ^bytes, "image/png"} = Ontic.Attachments.read(image_id, true)
    assert Repo.get!(Session, id).thread_id == thread.id
  end

  @tag spec: [
         "ontic.web.threads.req.project_thread_page",
         "ontic.web.shell.req.project_thread_rows",
         "ontic.web.shell.req.row_meta"
       ]
  test "Archive thread shows Undo, keeps one current rail entry, and Undo brings it back",
       %{conn: conn, s: s} do
    thread = thread!(s.triage, %{title: "Sort it", harness: :claude, profile: "work"})
    view = page(conn, "/chat/" <> thread.id)

    # An off thread has a rail row only while it is open.
    assert current(view) == ["thread-row-" <> thread.id]

    view |> element("#thread-info") |> render_click()
    view |> element("#archive-thread") |> render_click()
    assert %ThreadRecord{archived_at: %DateTime{}} = Threads.get(thread.id)
    assert has_element?(view, "#thread-toast", "Archived this thread.")
    assert has_element?(view, "#thread-archived")
    assert has_element?(view, "#thread-archived-line #archived-bring-back")

    # The open archived thread keeps a row under its PM, which reads as its parent.
    assert eventually(fn -> current(view) == ["thread-row-" <> thread.id] end, 2_000)
    assert has_element?(view, "#rail #thread-row-triage-pm[data-state=rest]")

    view |> element("#thread-toast button", "Undo") |> render_click()
    assert %ThreadRecord{archived_at: nil} = Threads.get(thread.id)
    refute has_element?(view, "#thread-toast")
    refute has_element?(view, "#thread-archived-line")
    assert eventually(fn -> current(view) == ["thread-row-" <> thread.id] end, 2_000)

    # So does one that no row stands above.
    {:ok, alone} = Threads.create_standalone(%{title: "On its own"}, by: :owner)
    {:ok, _archived} = Threads.archive(alone)
    lone = page(conn, "/chat/" <> alone.id)
    assert eventually(fn -> current(lone) == ["thread-row-" <> alone.id] end, 2_000)

    # Opened fresh, an archived thread lights its own row too, and the
    # line above the composer brings it back.
    {:ok, _archived} = Threads.archive(Threads.get(thread.id))
    view = page(conn, "/chat/" <> thread.id)
    assert eventually(fn -> current(view) == ["thread-row-" <> thread.id] end, 2_000)
    view |> element("#archived-bring-back") |> render_click()
    assert %ThreadRecord{archived_at: nil} = Threads.get(thread.id)
  end

  @tag spec: "ontic.web.shell.req.project_thread_rows"
  test "an ended thread of the owner stands in Needs you while its reply is unread, then in Recent",
       %{conn: conn, s: s} do
    [unread, read] =
      for title <- ["Unread", "Read"] do
        thread = thread!(s.triage, %{title: title, harness: :claude, profile: "work"})
        now = DateTime.utc_now()

        session =
          Ontic.ToolsHelpers.session!(s.pm, %{
            thread_id: thread.id,
            turn: 0,
            status: :ended,
            end_reason: :idle,
            ended_at: now,
            last_visit_at: if(title == "Read", do: DateTime.add(now, 60))
          })

        Repo.insert!(%Ontic.Sessions.Turn{
          session_id: session.id,
          seq: 1,
          by: :owner,
          project_id: thread.project_id,
          started_at: now,
          ended_at: now
        })

        "#thread-row-" <> thread.id
      end

    view = page(conn, "/projects")
    assert has_element?(view, "#rail-needs-you " <> unread, "Unread")
    assert has_element?(view, "#rail-recent " <> read, "Read")
  end

  @tag spec: "ontic.domains.req.owner_any_login"
  test "a personal project's New thread offers every login, its own first",
       %{conn: conn} do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Ontic.Projects.create(:owner, %{
        name: "Personal #{u}",
        slug: "personal-#{u}",
        domain: :personal
      })

    {:ok, %{agent: pm}} =
      Agents.create(:owner, %{
        slug: "personal-#{u}-pm",
        name: "Personal #{u} PM",
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :ask
      })

    {:ok, project} = Ontic.Projects.update(:owner, project, %{lead_agent_id: pm.id})

    {:ok, view, _html} = live(conn, "/projects/" <> project.slug)
    render_async(view)
    view |> element("#new-thread") |> render_click()

    for pair <- ~w(claude-personal claude-work codex-work),
        do: assert(has_element?(view, "#new-thread-sheet #new-thread-#{pair}"))

    html = render(view)
    {personal, _} = :binary.match(html, "new-thread-claude-personal")
    {work, _} = :binary.match(html, "new-thread-claude-work")
    assert personal < work
  end
end
