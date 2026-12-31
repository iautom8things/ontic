defmodule OnticWeb.PlaceMenuTest do
  # The button that says where a started thread runs, and its menu
  # (ontic.web.threads.req.place_button).
  use OnticWeb.ConnCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :web_threads

  import Phoenix.LiveViewTest

  import Ontic.RuntimeCase,
    only: [await_event: 2, await_status: 2, eventually: 1, eventually: 2, say!: 3]

  alias Ontic.{FakeHarness, FleetStub, Projects, Runtime, Threads, ToolsHelpers}
  alias Ontic.Fleet.Store
  alias Ontic.Threads.Place

  setup :register_and_log_in_owner

  setup do
    owner = self()
    ToolsHelpers.clean_secrets(%{})
    ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

    {:ok, thread} =
      Threads.create_standalone(%{harness: :claude, profile: "personal", model: "opus"},
        by: :owner
      )

    %{thread: thread}
  end

  defp start!(thread, text) do
    {:ok, thread} = Threads.name_from_message(thread, "Fix the invoice")
    {:ok, id} = Runtime.start_session(thread.agent_id, thread_id: thread.id)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    await_event(id, {:session_started, _})
    say!(id, "m-1", text)
    id
  end

  defp page(conn, thread) do
    {:ok, view, _html} = live(conn, ~p"/chat/#{thread.id}")

    assert eventually(
             fn -> :sys.get_state(view.pid).socket.assigns[:loading_history] == nil end,
             5_000
           )

    view
  end

  defp open(view), do: view |> element("#composer-place-button") |> render_click()

  @tag spec: "ontic.web.threads.req.place_button"
  test "the button takes over from the line above the field once a thread started", %{
    conn: conn,
    thread: thread
  } do
    view = page(conn, thread)
    refute has_element?(view, "#composer-place-button")

    id = start!(thread, "hello")
    await_status(id, :idle)
    view = page(conn, thread)
    machine = Ontic.Instances.name()

    assert has_element?(
             view,
             "#composer-switch #composer-place-button",
             "No project on #{machine}"
           )

    refute has_element?(view, "#new-where")

    # A project with no repo takes the thread as it stands.
    {:ok, project} = Projects.create(:owner, %{name: "Green", domain: :personal})
    open(view)
    assert has_element?(view, "#place-note", "The whole conversation comes along.")
    assert has_element?(view, "#place-project-none[aria-current=true]")
    view |> element("#place-project-#{project.id}") |> render_click()
    render_async(view)

    assert eventually(fn ->
             has_element?(view, "#composer-place-button", "Green on #{machine}")
           end)

    refute has_element?(view, "#place-sheet")

    assert has_element?(
             view,
             "#entries",
             "Moved to Green, its own folder. The whole conversation"
           )

    assert Threads.get(thread.id).project_id == project.id

    # Back where it was, the line goes, and the next session starts nowhere new.
    open(view)
    view |> element("#place-project-none") |> render_click()
    render_async(view)
    assert eventually(fn -> not has_element?(view, "#entries", "Moved to") end)

    assert Threads.get(thread.id).project_id == nil

    # A second move leaves the first one's line where it is.
    {:ok, moved} = Place.go(Threads.get(thread.id), project, :keep)
    id = start!(moved, "hello again")
    await_status(id, :idle)
    view = page(conn, thread)
    open(view)
    view |> element("#place-project-none") |> render_click()
    render_async(view)
    assert eventually(fn -> has_element?(view, "#entries", "Moved to no project") end)
    assert has_element?(view, "#entries", "Moved to Green")
  end

  @tag spec: "ontic.web.threads.req.place_button"
  test "during a turn it says what waits and what stays behind, and Stay here moves nothing", %{
    conn: conn,
    thread: thread
  } do
    id = start!(thread, "hello")
    await_status(id, :idle)
    File.write!(Path.join(Place.path(thread), "draft.md"), "x")
    path = Ontic.TestTmp.dir!("next-place")
    view = page(conn, thread)

    # The turn starts while the page is open.
    say!(id, "m-2", "!hang")
    await_status(id, :running)
    assert eventually(fn -> has_element?(view, "#composer-stop") end)

    open(view)
    assert has_element?(view, "#place-note", "Moves after this turn.")
    view |> element("#place-folders") |> render_click()
    view |> form("#place-typed", %{path: "/nowhere/x"}) |> render_submit()
    render_async(view)
    assert has_element?(view, "#place-confirm", "1 file stays behind in the thread's own folder.")
    view |> element("#place-move") |> render_click()
    assert has_element?(view, "#place-refused", "There is no folder at /nowhere/x")
    assert Threads.get(thread.id).folder == nil

    view |> form("#place-typed", %{path: path}) |> render_submit()
    render_async(view)
    view |> element("#place-cancel") |> render_click()
    assert Threads.get(thread.id).folder == nil

    view |> element("#place-folders") |> render_click()
    view |> form("#place-typed", %{path: path}) |> render_submit()
    render_async(view)
    view |> element("#place-move") |> render_click()

    assert eventually(fn ->
             has_element?(
               view,
               "#composer-place-line",
               "Moves to no project, folder #{Path.basename(path)} after this turn."
             )
           end)

    assert has_element?(view, "#place-stop-now")
    refute has_element?(view, "#composer-switching")
    assert Threads.get(thread.id).folder == path
  end

  @tag spec: "ontic.web.threads.req.place_button"
  test "a mark and a lead are one line of caution, never a refusal", %{conn: conn, thread: thread} do
    {:ok, from} = Projects.create(:owner, %{name: "From here", domain: :personal})
    {:ok, work} = Projects.create(:owner, %{name: "Payroll", domain: :work})
    id = start!(thread, "hello")
    await_status(id, :idle)

    view = page(conn, thread)
    open(view)
    view |> element("#place-project-#{work.id}") |> render_click()
    render_async(view)
    assert has_element?(view, "#place-confirm", "Payroll is Work, but this login is Personal.")

    {:ok, filed} = Threads.attach_project(Threads.get(thread.id), from)
    {:ok, _} = Projects.update(:owner, from, %{lead_thread_id: filed.id})
    view = page(conn, thread)
    open(view)
    view |> element("#place-project-#{work.id}") |> render_click()
    render_async(view)

    assert has_element?(
             view,
             "#place-confirm",
             "This thread is the PM of From here. After the move it is the PM of Payroll."
           )

    refute has_element?(view, "#place-confirm", "this login")
    view |> element("#place-move") |> render_click()
    assert Threads.get(thread.id).project_id == work.id
    assert Projects.get(work.id, as: :owner).lead_thread_id == thread.id
  end

  @tag spec: "ontic.web.threads.req.place_button"
  test "another machine takes the thread, one out of reach says so, and the line says what waits",
       %{
         conn: conn,
         thread: thread
       } do
    FleetStub.use_stub!()

    choices = [
      %{project: "payroll", name: "Payroll", domain: "work"},
      %{project: nil, name: "Standalone", domain: "work"}
    ]

    FleetStub.online!("annex", FleetStub.snapshot(), &Req.Test.json(&1, %{"choices" => choices}))
    FleetStub.peer!("attic")

    id = start!(thread, "hello")
    await_status(id, :idle)
    view = page(conn, thread)
    open(view)
    assert has_element?(view, "#place-machine-attic[disabled]", "Cannot be reached now")
    refute has_element?(view, "#place-machine-annex", "Cannot be reached now")
    view |> element("#place-machine-annex") |> render_click()
    render_async(view)
    assert has_element?(view, "#place-away-0", "No project")
    view |> element("#place-away-1", "Payroll") |> render_click()
    render_async(view)
    assert has_element?(view, "#place-confirm", "Payroll is Work, but this login is Personal.")
    assert has_element?(view, "#place-note", "The whole conversation comes along.")
    assert Threads.get(thread.id).away == nil
    view |> element("#place-move") |> render_click()
    refute has_element?(view, "#place-sheet")
    assert has_element?(view, "#composer-place-line", "Moves to Payroll on annex.")

    assert [%{args: %{"to" => "annex", "project" => "payroll", "from" => nil}}] =
             all_enqueued(worker: Ontic.Jobs.ThreadAway)

    view |> element("#place-stay") |> render_click()
    refute has_element?(view, "#composer-place-line")
    assert Threads.get(thread.id).away == nil

    # Where it went on is one tap away.
    leave = %{move: Ontic.Jobs.ThreadAway.id(), instance: "annex", project: "Payroll"}
    {:ok, left} = Ontic.Threads.Away.leave(Threads.get(thread.id), leave)

    # A second move is refused, and the refusal goes once the first one is over.
    open(view)
    view |> element("#place-machine-annex") |> render_click()
    render_async(view)
    view |> element("#place-away-1", "Payroll") |> render_click()
    render_async(view)
    view |> element("#place-move") |> render_click()
    assert has_element?(view, "#place-refused", "This thread is moving to annex already.")
    {:ok, _} = Ontic.Threads.Away.gone(left, leave.move, leave.move)
    assert eventually(fn -> not has_element?(view, "#place-refused") end)

    assert eventually(fn ->
             has_element?(view, "#place-gone[href='/instances/annex/chat/#{leave.move}']")
           end)
  end

  @tag spec: "ontic.web.threads.req.place_button"
  test "a machine that only connects here is named, with where the thread moves from", %{
    conn: conn,
    thread: thread
  } do
    FleetStub.use_stub!()

    for name <- ~w(annex attic),
        do: FleetStub.peer!(name, %{they_connect: true, enabled: false})

    Store.update("annex", &Store.on_line(&1, true))

    id = start!(thread, "hello")
    await_status(id, :idle)
    view = page(conn, thread)
    open(view)

    for name <- ~w(annex attic) do
      assert has_element?(view, "#place-machine-#{name}[disabled]", name)
      refute has_element?(view, "#place-machine-#{name}", "Cannot be reached now")
      assert has_element?(view, "#place-connects-#{name}", "in the Ontic of #{name}.")
    end
  end

  # A page that reads the thread before the commit sees the old state, and hears nothing more.
  @tag spec: "ontic.web.threads.req.place_button"
  test "the page hears that the thread went on only once that is saved", %{
    conn: conn,
    thread: thread
  } do
    id = start!(thread, "hello")
    await_status(id, :idle)
    leave = %{move: Ontic.Jobs.ThreadAway.id(), instance: "annex", project: "Payroll"}
    {:ok, left} = Ontic.Threads.Away.leave(Threads.get(thread.id), leave)
    view = page(conn, thread)
    assert has_element?(view, "#composer-place-line", "Moves to Payroll on annex.")
    Phoenix.PubSub.subscribe(Ontic.PubSub, Threads.topic(thread.id))

    {:ok, _} =
      Ontic.Repo.transact(fn ->
        {:ok, gone} = Ontic.Threads.Away.gone(left, leave.move, leave.move)
        # The page is done with all it heard by now.
        :sys.get_state(view.pid)
        refute_received {:thread_tucked, _id}
        {:ok, gone}
      end)

    assert_received {:thread_tucked, _id}
    assert has_element?(view, "#place-gone[href='/instances/annex/chat/#{leave.move}']")
  end
end
