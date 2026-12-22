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
  test "starter registry threads save Ask on Codex creation and switch under a Run free Claude PM",
       %{conn: conn} do
    %{agent: pm, project: project} = Ontic.RuntimeCase.env_pm!()
    {:ok, project} = Ontic.Projects.update(:owner, project, %{lead_agent_id: pm.id})
    {:ok, %{version: before}} = Agents.update(:owner, pm, %{permission: :run_free}, pm.version)
    assert %{harness: :claude, permission: :run_free} = before

    Ontic.TestEnv.put(Ontic.Instances.Config,
      seed_set: :starter,
      enabled_harnesses: [:claude, :codex]
    )

    {:ok, picker, _} = live(conn, ~p"/projects/agent-env")
    render_async(picker)
    picker |> element("#new-thread") |> render_click()

    assert {:error, {:live_redirect, %{to: "/chat/" <> id}}} =
             picker |> element("#new-thread-codex-personal") |> render_click()

    assert %ThreadRecord{harness: :codex, permission: :ask} = Threads.get(id)
    assert sessions(id) == 0
    assert :ok = Runtime.Launch.check_native(OnticWeb.ThreadLive.Thread.load(id).version)

    assert %{permission: :run_free} = claude = thread!(project, %{})
    view = page(conn, "/chat/" <> claude.id)
    render_click(view, "pick_harness", %{"pair" => "codex:personal"})
    assert %ThreadRecord{harness: :codex, permission: :ask} = Threads.get(claude.id)
    assert has_element?(view, "#permission-switch[disabled][aria-checked=false]")
    assert Agents.current_version(Agents.get(pm.id)).id == before.id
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

    # Opened fresh, an archived thread lights its own row too, and the
    # line above the composer brings it back.
    {:ok, _archived} = Threads.archive(Threads.get(thread.id))
    view = page(conn, "/chat/" <> thread.id)
    assert eventually(fn -> current(view) == ["thread-row-" <> thread.id] end, 2_000)
    view |> element("#archived-bring-back") |> render_click()
    assert %ThreadRecord{archived_at: nil} = Threads.get(thread.id)
  end

  @tag spec: "ontic.domains.req.allowed"
  test "Personal project New thread picker hides work profiles by default and groups them below personal profiles when shared",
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
    refute has_element?(view, "#project-about", "Work profiles allowed.")

    view |> element("#new-thread") |> render_click()
    assert has_element?(view, "#new-thread-sheet #new-thread-claude-personal")
    refute has_element?(view, "#new-thread-sheet #new-thread-claude-work")
    refute has_element?(view, "#new-thread-sheet #new-thread-codex-work")
    refute has_element?(view, "#new-thread-shared-work")

    # When the owner explicitly allows work profiles on the personal project,
    # both the header and sheet explain it and personal profiles come first.
    {:ok, _} = Ontic.Projects.update(:owner, project, %{allow_work_profiles: true})
    {:ok, view, _html} = live(conn, "/projects/" <> project.slug)
    render_async(view)
    assert has_element?(view, "#project-about", "Work profiles allowed.")

    view |> element("#new-thread") |> render_click()
    html = render(view)
    assert has_element?(view, "#new-thread-shared-work", "Work profiles allowed")
    assert has_element?(view, "#new-thread-shared-work #new-thread-claude-work")

    {personal_at, _} = :binary.match(html, "new-thread-claude-personal")
    {work_at, _} = :binary.match(html, "new-thread-claude-work")
    assert personal_at < work_at
  end
end
