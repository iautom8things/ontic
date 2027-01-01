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
  alias Ontic.Threads.{Away, Place}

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

  # A linked machine with these projects, or one whose Ontic does not list them.
  defp machine!(name, projects, fields \\ %{}) do
    listed = if projects, do: %{"leads" => projects}, else: %{}
    snapshot = Map.merge(FleetStub.snapshot(), listed)
    FleetStub.peer!(name, Map.merge(%{status: :online, snapshot: snapshot}, fields))
  end

  @tag spec: "ontic.web.threads.req.place_button"
  test "one pick, the machine, and the thread goes on in the same project there", %{conn: conn} do
    FleetStub.use_stub!()
    attrs = %{name: "Payroll", domain: :work, repo_key: "acme/payroll"}
    {:ok, project} = Projects.create(:owner, attrs)

    {:ok, thread} =
      Threads.create(project, %{harness: :claude, profile: "work", model: "opus"}, by: :owner)

    # Its repo decides. The name is another project there.
    machine!("annex", [
      %{"slug" => "payroll", "name" => "Payroll", "domain" => "work", "repo" => "acme/other"},
      %{"slug" => "pay", "name" => "Pay desk", "domain" => "work", "repo" => "Acme/payroll"}
    ])

    machine!("barn", [%{"slug" => "payroll", "name" => "Payroll", "domain" => "work"}])
    machine!("cellar", nil)
    machine!("loft", [], %{allowed_domains: [:personal]})
    FleetStub.peer!("attic")

    id = start!(thread, "hello")
    await_status(id, :idle)
    view = page(conn, thread)
    open(view)

    for {name, why} <- [
          {"attic", "Cannot be reached now"},
          {"barn", "Does not have Payroll"},
          {"cellar", "Needs a newer Ontic"},
          {"loft", "Takes no work threads"}
        ] do
      assert has_element?(view, "#place-machine-#{name}[disabled]")
      assert has_element?(view, "#place-why-#{name}", why)
    end

    view |> element("#place-machine-annex:not([disabled])") |> render_click()
    render_async(view)
    refute has_element?(view, "#place-sheet")
    assert has_element?(view, "#composer-place-line", "Moves to Pay desk on annex.")

    assert [%{args: %{"to" => "annex", "project" => "pay", "from" => nil}}] =
             all_enqueued(worker: Ontic.Jobs.ThreadAway)

    view |> element("#place-stay") |> render_click()
    refute has_element?(view, "#composer-place-line")
    assert Threads.get(thread.id).away == nil
  end

  @tag spec: [
         "ontic.web.threads.req.place_button",
         "ontic.runtime.session.req.thread_adds_project"
       ]
  test "a machine without the project gets it with the same tap, and one that cannot says why", %{
    conn: conn
  } do
    FleetStub.use_stub!()
    test = self()

    {:ok, project} =
      Projects.create(:owner, %{name: "Payroll", domain: :work, repo_key: "acme/payroll"})

    {:ok, thread} =
      Threads.create(project, %{harness: :claude, profile: "work", model: "opus"}, by: :owner)

    none = Map.put(FleetStub.snapshot(), "leads", [])

    FleetStub.online!("annex", none, fn conn ->
      send(test, {:asked, conn.method, conn.request_path})

      if conn.method == "GET",
        do: Req.Test.json(conn, %{"state" => "can"}),
        else:
          Req.Test.json(conn, %{
            "project" => %{"slug" => "pay", "name" => "Payroll"},
            "note" => nil
          })
    end)

    id = start!(thread, "hello")
    await_status(id, :idle)
    view = page(conn, thread)
    open(view)
    render_async(view)

    assert has_element?(
             view,
             "#place-why-annex",
             "One tap adds Payroll there and moves the thread"
           )

    refute_received {:asked, "POST", _path}

    view |> element("#place-machine-annex:not([disabled])") |> render_click()
    render_async(view)
    assert has_element?(view, "#composer-place-line", "Adds Payroll on annex, then moves there.")

    # The project comes first, by itself, and only then the move into it.
    assert [%{args: %{"add" => %{"own" => _slug}, "project" => nil} = args} = job] =
             all_enqueued(worker: Ontic.Jobs.ThreadAway)

    job |> Ecto.Changeset.change(state: "executing") |> Ontic.Repo.update!()

    assert :ok = perform_job(Ontic.Jobs.ThreadAway, args)
    assert_received {:asked, "POST", "/peer/v1/operator/projects"}

    assert Enum.any?(
             all_enqueued(worker: Ontic.Jobs.ThreadAway),
             &match?(%{"add" => nil, "project" => "pay", "to" => "annex"}, &1.args)
           )

    assert Threads.get(thread.id).away["state"] == "waiting"

    view |> element("#place-stay") |> render_click()
    assert Threads.get(thread.id).away == nil
  end

  @tag spec: ["ontic.web.threads.req.place_button", "ontic.agents.project_clone"]
  test "a machine that clones the repo says before the tap how big it is and what stays", %{
    conn: conn
  } do
    FleetStub.use_stub!()
    path = Ontic.TestTmp.board!(Ontic.TestTmp.physical_dir!("payroll"), beadwork: false)
    url = "https://github.com/acme/payroll.git"
    {_, 0} = System.cmd("git", ["remote", "add", "origin", url], cd: path)

    {:ok, project} =
      Projects.create(:owner, %{
        name: "Payroll",
        domain: :work,
        repo_key: "acme/payroll",
        workdir: path
      })

    {:ok, thread} =
      Threads.create(project, %{harness: :claude, profile: "work", model: "opus"}, by: :owner)

    FleetStub.online!("annex", Map.put(FleetStub.snapshot(), "leads", []), fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)
      assert conn.query_params["clone_url"] == url
      Req.Test.json(conn, %{"state" => "clone"})
    end)

    id = start!(thread, "hello")
    await_status(id, :idle)
    File.write!(Path.join(Place.path(Threads.get(thread.id)), "draft.md"), "x")
    view = page(conn, thread)
    open(view)
    render_async(view)

    why = "One tap clones the repo there (1 MB), adds Payroll and moves the thread"
    assert has_element?(view, "#place-why-annex", why)
    assert has_element?(view, "#place-why-annex", "not committed or not pushed stays behind.")
    assert has_element?(view, "#place-why-annex", "1 file stays behind")

    view |> element("#place-machine-annex:not([disabled])") |> render_click()
    render_async(view)
    refute has_element?(view, "#place-sheet")

    assert has_element?(
             view,
             "#composer-place-line",
             "Copies the repo to annex, then adds Payroll"
           )

    assert [%{args: %{"add" => %{"clone" => %{"clone_url" => ^url}}}}] =
             all_enqueued(worker: Ontic.Jobs.ThreadAway)

    view |> element("#place-stay") |> render_click()
    assert Threads.get(thread.id).away == nil
  end

  @tag spec: "ontic.web.threads.req.place_button"
  test "a thread in no project moves without one, says first what stays, and only once", %{
    conn: conn,
    thread: thread
  } do
    FleetStub.use_stub!()
    machine!("annex", [], %{allowed_domains: [:work, :personal]})
    id = start!(thread, "hello")
    await_status(id, :idle)

    {:ok, _watch} =
      Ontic.Watches.create(Ontic.Repo.get!(Ontic.Sessions.Session, id), %{
        "kind" => "timer",
        "label" => "look again",
        "delay_seconds" => 3600
      })

    view = page(conn, thread)
    open(view)
    view |> element("#place-machine-annex") |> render_click()
    render_async(view)
    assert has_element?(view, "#place-confirm", "Its timer stays here with the old thread.")
    assert has_element?(view, "#place-note", "The whole conversation comes along.")
    assert Threads.get(thread.id).away == nil

    # A second move is refused, and the page goes along with the first one.
    leave = %{move: Ontic.Jobs.ThreadAway.id(), instance: "annex", project: nil}
    {:ok, left} = Ontic.Threads.Away.leave(Threads.get(thread.id), leave)
    view |> element("#place-move") |> render_click()
    assert has_element?(view, "#place-refused", "This thread is moving to annex already.")
    {:ok, _} = Ontic.Threads.Away.gone(left, leave.move, leave.move)
    assert_redirect(view, "/instances/annex/chat/#{leave.move}")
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
      refute has_element?(view, "#place-why-#{name}")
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
    assert_redirect(view, "/instances/annex/chat/#{leave.move}")
  end

  describe "a thread that goes on on another machine" do
    @describetag spec: "ontic.web.threads.req.went_on"

    setup %{thread: thread} do
      FleetStub.use_stub!()
      machine!("annex", [], %{allowed_domains: [:work, :personal]})
      id = start!(thread, "hello")
      await_status(id, :idle)
      leave = %{move: Ontic.Jobs.ThreadAway.id(), instance: "annex", project: nil}
      {:ok, left} = Away.leave(Threads.get(thread.id), leave)
      %{left: left, move: leave.move, there: "/instances/annex/chat/" <> leave.move}
    end

    defp say(view, text, mid),
      do: render_hook(view, "send", %{"text" => text, "message_id" => mid})

    test "takes the page along, with what was sent on the way", %{
      conn: conn,
      thread: thread,
      left: left,
      move: move,
      there: there
    } do
      view = page(conn, thread)
      {:ok, %{"session" => _}} = Away.pack(left, move)
      assert eventually(fn -> has_element?(view, "#composer-place-line", "Moving to") end)

      say(view, "Hi", "m-hi")
      say(view, "Where do you run?", "m-where")
      # The same one again, as the browser sends it after a reconnect.
      say(view, "Where do you run?", "m-where")
      sessions = Ontic.Repo.aggregate(Ontic.Sessions.Session, :count)

      {:ok, _} = Away.gone(Threads.get(thread.id), move, move)
      field = "peer:" <> Ontic.Fleet.Remote.key("annex", move)

      assert_push_event(view, "composer:carry", %{
        to: ^field,
        sent: [%{text: "Hi"}, %{text: "Where do you run?"}]
      })

      assert_redirect(view, there)
      assert Ontic.Repo.aggregate(Ontic.Sessions.Session, :count) == sessions
    end

    @tag spec: "ontic.runtime.session.req.thread_away"
    test "shows the conversation from the other machine before anything runs here", %{conn: conn} do
      id = Ecto.UUID.generate()
      at = "2026-12-09T09:00:00Z"

      said = [
        Ontic.ClaudeTranscript.prompt("The word is zebra", at),
        Ontic.ClaudeTranscript.said("msg-1", "I will remember zebra", at)
      ]

      path = Path.join(Ontic.TestTmp.dir!("conversation"), "file")
      File.write!(path, Enum.map_join(said, "", &(Jason.encode!(&1) <> "\n")))

      session = %{"harness" => "claude", "id" => id, "cwd" => "/there", "file" => id <> ".jsonl"}
      pack = %{"title" => "Zebra", "harness" => "claude", "model" => "opus", "session" => session}
      {:ok, thread} = Away.arrive(Ontic.Jobs.ThreadAway.id(), pack, nil, path, "annex")

      # What Claude's own reader finds in the file that came along.
      pointer = Place.last(thread).pointer
      {:ok, messages} = Ontic.Harness.History.Claude.read(pointer)
      config = Ontic.Env.get(FakeHarness, [])
      ToolsHelpers.put_env(FakeHarness, Keyword.put(config, :histories, %{id => messages}))

      view = page(conn, thread)
      assert has_element?(view, "#entries", "The word is zebra")
      assert has_element?(view, "#entries", "I will remember zebra")
    end

    test "gives the message to the thread here when the move fails", %{
      conn: conn,
      thread: thread,
      left: left,
      move: move
    } do
      view = page(conn, thread)
      {:ok, _pack} = Away.pack(left, move)
      assert eventually(fn -> has_element?(view, "#composer-place-line", "Moving to") end)
      say(view, "Hi", "m-hi")
      {:ok, _} = Away.failed(Threads.get(thread.id), move, "annex did not answer.")

      assert eventually(fn -> has_element?(view, "#entries", "Hi") end, 5_000)
      assert has_element?(view, "#composer-place-line", "annex did not answer.")
    end

    test "leaves a line in place of the field, and is not moved there twice", %{
      conn: conn,
      thread: thread,
      left: left,
      move: move,
      there: there
    } do
      {:ok, _pack} = Away.pack(left, move)
      {:ok, gone} = Away.gone(Threads.get(thread.id), move, move)

      view = page(conn, thread)
      assert has_element?(view, "#went-on", "This thread went on in no project on annex.")
      assert has_element?(view, "#went-on-open[href='#{there}']")
      refute has_element?(view, "#composer-input")

      view |> element("#went-on-here") |> render_click()
      refute has_element?(view, "#went-on")
      assert has_element?(view, "#composer-input")

      open(view)
      assert has_element?(view, "#place-machine-annex[disabled]")
      assert has_element?(view, "#place-why-annex", "It runs on annex now.")
      assert has_element?(view, "#place-open-annex[href='#{there}']")

      again = %{move: Ontic.Jobs.ThreadAway.id(), instance: "annex", project: nil}
      assert Away.leave(gone, again) == {:error, "It runs on annex now."}
    end
  end
end
