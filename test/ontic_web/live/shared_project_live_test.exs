defmodule OnticWeb.SharedProjectLiveTest do
  # What a machine only for work shows of the personal project that another machine shares with
  # it: the project, its lead and its threads, and no control that machine would refuse.
  use OnticWeb.ConnCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :web_threads
  @moduletag spec: "ontic.access.req.shared_project"

  import Ontic.RuntimeCase, only: [eventually: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, ToolsHelpers}
  alias Ontic.Fleet.{Remote, Store, Tickets}
  alias OnticWeb.Components.WorkerMenu
  alias OnticWeb.LinkedRows
  alias OnticWeb.ThreadLive.{ContextMenu, Kept}

  @path "/instances/annex/chat/larkspur-lead"

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!(thread_backoff: [20])
    ToolsHelpers.seed!()
    :ok
  end

  # The lead is settled there, so it has no row and stands among the leads alone.
  defp snapshot do
    %{
      "leads" => [
        %{
          "slug" => "larkspur",
          "name" => "Larkspur",
          "domain" => "personal",
          "shared" => true,
          "lead" => %{"slug" => "larkspur-lead", "name" => "Larkspur lead"}
        }
      ],
      "agents" => [
        %{
          "key" => "thread:plan",
          "slug" => "plan",
          "name" => "A plan",
          "presence" => "idle",
          "open" => true,
          "harness" => "claude",
          "domain" => "personal",
          "shared" => true,
          "project_slug" => "larkspur",
          "project_name" => "Larkspur"
        }
      ],
      "workers" => [
        %{
          "ref" => "ls-1",
          "title" => "Trim the hedge",
          "state" => "running",
          "project" => "larkspur",
          "domain" => "personal",
          "shared" => true
        }
      ]
    }
  end

  defp page do
    %{
      "thread" => %{
        "slug" => "larkspur-lead",
        "kind" => "chat",
        "name" => "Larkspur lead",
        "harness" => "claude",
        "domain" => "personal",
        "shared" => true,
        "takes" => ["files"],
        "record" => %{"id" => "larkspur-lead", "title" => "Larkspur lead"},
        "project" => %{"name" => "Larkspur", "slug" => "larkspur", "domain" => "personal"}
      },
      "entries" => [
        %{
          "id" => "msg-a-0",
          "type" => "agent",
          "text" => "The hedge is trimmed.",
          "head" => true,
          "done" => true,
          "at" => "2026-12-09T09:00:05Z"
        }
      ],
      "session_id" => "0193a0a0-0000-7000-8000-0000000000b1",
      "status" => "running",
      "live" => %{"text" => "Working", "work" => []}
    }
  end

  # annex shares the project until the test sends its stub :close.
  defp annex!(thread \\ %{}) do
    test = self()
    page = update_in(page(), ["thread"], &Map.merge(&1, thread))
    open? = :atomics.new(1, [])

    FleetStub.online!("annex", snapshot(), fn conn ->
      closed = fn conn ->
        conn
        |> Plug.Conn.put_status(403)
        |> Req.Test.json(%{"error" => "This link is for work only."})
      end

      case {conn.method, :atomics.get(open?, 1)} do
        {"GET", 0} ->
          case conn.private.req_private do
            %{ontic_thread: {owner, ref}} ->
              data = "event: page\ndata: #{Jason.encode!(page)}\n\n"
              send(owner, {:remote_thread, ref, {:data, data}})
              # After the page, so a test that hears of the stream finds the page drawn.
              send(test, {:stream, self()})
              receive do: (:close_stream -> Plug.Conn.send_resp(conn, 200, ""))

            _read ->
              project = %{"slug" => "larkspur", "domain" => "personal", "shared" => true}
              project = Map.merge(project, %{"boards" => [], "workers" => []})
              project? = String.ends_with?(conn.request_path, "/projects/larkspur")
              Req.Test.json(conn, if(project?, do: project, else: page))
          end

        {"GET", 1} ->
          send(test, :refused)
          closed.(conn)

        {"POST", 0} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test, {:posted, conn.request_path, Jason.decode!(body)})
          Req.Test.json(conn, %{"outcome" => "ok"})

        {"POST", 1} ->
          closed.(conn)
      end
    end)

    &:atomics.put(open?, 1, if(&1, do: 0, else: 1))
  end

  defp open!(conn) do
    {:ok, view, _html} = live(conn, @path)
    assert_receive {:stream, stream}
    assert render(view) =~ "The hedge is trimmed."
    {view, stream}
  end

  defp say(view, text, mid),
    do:
      view |> element("#composer") |> render_hook("send", %{"text" => text, "message_id" => mid})

  test "the project stands on Projects, and its page has no button that annex refuses", %{
    conn: conn
  } do
    annex!()
    {:ok, view, _html} = live(conn, "/projects")
    assert has_element?(view, "#peer-project-row-annex--larkspur", "Larkspur")

    {:ok, view, _html} = live(conn, "/instances/annex/projects/larkspur?tab=work")
    assert has_element?(view, "#remote-open-lead[href='#{@path}']", "Larkspur lead")
    refute has_element?(view, "#remote-new-thread")
    assert has_element?(view, "#worker-annex--ls-1", "Trim the hedge")
    refute has_element?(view, "#worker-annex--ls-1-stop")
  end

  test "a machine that shares all of it takes a new thread there", %{conn: conn} do
    annex!()
    Store.update("annex", &%{&1 | allowed_domains: [:work]})
    # Under a work focus alone the project is not in sight.
    assert "annex" not in Remote.start_machines(:personal)
    assert {:error, {:refused, _}} = Remote.thread_choices("annex", :personal)

    Store.update("annex", &put_in(&1, [:snapshot, "capabilities"], %{"shared_starts" => true}))
    assert "annex" in Remote.start_machines(:personal)
    assert "annex" not in Remote.thread_machines(:personal)

    [row] = Remote.agents()
    assert LinkedRows.menu(row, false) == %{new_here: %{machine: "annex", there: "larkspur"}}

    {:ok, view, _html} = live(conn, "/instances/annex/projects/larkspur")
    view |> element("#remote-new-thread") |> render_click()
    assert_receive {:posted, "/peer/v1/operator/threads", asked}
    assert %{"project" => "larkspur", "domains" => "personal"} = asked
  end

  test "its tickets are asked for under its own domain, only when that machine gives them" do
    annex!()
    Store.update("annex", &%{&1 | allowed_domains: [:work]})
    machine = fn -> Enum.find(Tickets.machines(), &(&1.name == "annex")) end
    assert %{domains: [:work], shared: []} = machine.()

    give =
      &put_in(&1, [:snapshot, "capabilities"], %{"tickets" => true, "shared_tickets" => true})

    Store.update("annex", give)
    assert %{domains: [:work, :personal], shared: [:personal]} = machine.()
  end

  test "its rows have no menu of acts, and Send to another agent lists its lead" do
    annex!()
    [row] = Remote.agents()
    assert row.shared? and row.domain == :personal
    assert LinkedRows.menu(row, false) == %{}
    # Shared as a whole it has the acts of a row, but for the ones that move it or edit its agent.
    menu = LinkedRows.menu(%{row | whole?: true}, false)
    assert %{tuck: %{}, pin: %{}, record: %{title: "A plan"}, moves?: false, edit: nil} = menu

    # A worker's row has Stop only when the project is shared as a whole.
    stop = fn ->
      [worker] = Remote.workers()
      WorkerMenu.linked([worker], "worker-" <> worker.key).stop
    end

    assert stop.() == nil

    whole =
      &update_in(&1, [:snapshot, "workers", Access.all()], fn w -> Map.put(w, "whole", true) end)

    Store.update("annex", whole)
    assert stop.() == "remote_stop"

    targets = ContextMenu.linked_targets(nil, Store.list())
    assert Enum.map(targets, & &1.label) == ["A plan", "Larkspur lead"]
    assert ContextMenu.linked_targets(@path, Store.list()) |> Enum.map(& &1.label) == ["A plan"]
    # A note with a picture of the page goes there too.
    targets = ContextMenu.linked_targets(nil, Store.list(), false)
    assert Enum.map(targets, & &1.label) == ["A plan", "Larkspur lead"]
    assert Enum.all?(["plan", "larkspur-lead"], &Remote.thread_takes_files?("annex", &1))

    FleetStub.older!("annex")
    refute Remote.thread_takes_files?("annex", "plan")
  end

  @tag spec: "ontic.web.shell.req.page_snap_handoff"
  test "Add to message puts the picture on the thread's field here, and it goes when they send",
       %{conn: conn} do
    annex!()

    chip = %{
      "kind" => "page",
      "label" => "Schedules",
      "path" => "/schedules",
      "viewport" => %{"w" => 1440, "h" => 900},
      "theme" => "light"
    }

    path = Path.join(System.tmp_dir!(), "snap-#{System.unique_integer([:positive])}.png")
    File.write!(path, Ontic.Parts.SnapStub.png())
    on_exit(fn -> File.rm(path) end)

    params = %{
      "target" => "peer:annex/larkspur-lead",
      "comment" => "Louder.",
      "chip" => Jason.encode!(chip),
      "png" => %Plug.Upload{path: path, filename: "Schedules.png", content_type: "image/png"}
    }

    assert %{"path" => @path <> "?snap=" <> _ = to} =
             conn |> post("/snaps", params) |> json_response(200)

    {:ok, view, _html} = live(conn, to)
    assert_receive {:stream, _stream}
    assert_push_event(view, "composer:prefill", %{text: "Louder.", thread: "peer:annex--" <> _})
    assert_patch(view, @path)
    assert has_element?(view, "#composer", "Schedules.png")

    say(view, "Louder.", "m-9")
    assert [%{args: args}] = all_enqueued(worker: Kept)
    assert %{"message_id" => "m-9", "attachments" => %{"images" => [%{"name" => name}]}} = args
    assert name == "Schedules.png"
  end

  test "the owner reads the lead's thread, quotes into it and sends", %{conn: conn} do
    annex!()
    {view, _stream} = open!(conn)

    for id <-
          ~w(thread-rename thread-rename-phone thread-more-activity diff-drawer-toggle
                 permission-switch thread-watch-pr composer-place-button composer-slash) do
      refute has_element?(view, "#" <> id), id
    end

    refute has_element?(view, "#composer[data-no-files]")

    assert has_element?(view, "#composer-stop")
    assert has_element?(view, "#thread-project", "Larkspur")
    render_click(view, "info")
    assert has_element?(view, "#session-info-state")

    for id <- ~w(session-info-record session-rotate archive-thread end-session thread-lead),
        do: refute(has_element?(view, "#" <> id), id)

    render_hook(view, "chip-add", %{
      "kind" => "quote",
      "by" => "agent",
      "label" => "Triage PM",
      "body" => "Ship the fix"
    })

    assert has_element?(view, "#composer-chips [data-chip=quote]", "Triage PM")
    say(view, "What do you say?", "m-1")
    render_async(view)
    assert_received {:posted, "/peer/v1/operator/threads/larkspur-lead/send", %{"text" => text}}
    assert text =~ "Ship the fix"
    assert text =~ "What do you say?"

    for words <- ["/btw why", "/decide We trim it", "/remember We trim it"] do
      say(view, words, "m-" <> words)
      assert has_element?(view, "#composer-error", "That command works on annex")
    end

    refute_received {:posted, _, _}
  end

  test "the page of a thread that annex shares as a whole has what the owner does with it", %{
    conn: conn
  } do
    record = %{"id" => Ecto.UUID.generate(), "title" => "Larkspur lead", "settled_at" => nil}
    annex!(%{"whole" => true, "permission" => "ask", "record" => record})
    {view, _stream} = open!(conn)

    for id <- ~w(thread-rename permission-switch thread-section),
        do: assert(has_element?(view, "#" <> id), id)

    render_click(view, "info")

    for id <- ~w(session-info-record session-rotate archive-thread end-session),
        do: assert(has_element?(view, "#" <> id), id)

    # Where it could move to is not asked, since it moves nowhere from here.
    render_async(view)
    refute_received {:posted, _, _}

    for id <- ~w(thread-lead composer-place-button thread-watch-pr),
        do: refute(has_element?(view, "#" <> id), id)

    view |> element("#archive-thread") |> render_click()
    render_async(view)
    assert_received {:posted, "/peer/v1/operator/threads/larkspur-lead/act/archive", _body}
  end

  test "the Artifacts tab says that they stay on annex until it shares all of the project", %{
    conn: conn
  } do
    annex!(%{"whole" => false})
    {view, _stream} = open!(conn)
    render_click(view, "inspect_tab", %{"tab" => "artifacts"})
    assert has_element?(view, "#artifacts-stay", "The artifacts of this thread stay on annex.")

    for id <- ~w(artifacts-find artifacts-failed artifacts-empty),
        do: refute(has_element?(view, "#" <> id), id)

    # A link to one in a message leads to the same line.
    render_click(view, "close_diff")
    render_click(view, "open_artifact", %{"item" => "annex--p-0011aabb"})
    assert has_element?(view, "#artifacts-stay")
  end

  test "the Artifacts tab lists them where annex shares all of the project", %{conn: conn} do
    lead = %{"slug" => "larkspur-pm", "name" => "Larkspur PM"}
    annex!(%{"whole" => true, "takes" => ~w(files activity artifacts), "made_by" => lead})
    {view, _stream} = open!(conn)
    render_click(view, "inspect_tab", %{"tab" => "artifacts"})
    render_async(view)
    assert has_element?(view, "#artifacts-list")
    refute has_element?(view, "#artifacts-stay")
    assert has_element?(view, "#artifacts-scope", "Whole project")
    refute has_element?(view, "#artifacts-older-ontic")
  end

  test "the Ledger and the commands work where annex says that it takes them", %{conn: conn} do
    annex!(%{"whole" => true, "takes" => ~w(files activity ledger commands)})
    {view, _stream} = open!(conn)
    assert has_element?(view, "#composer-slash")

    for {typed, act} <- [
          {"/btw Why?", "side_ask"},
          {"/decide Hedge: Trim it", "decide"},
          {"/remember We trim it in May", "remember"}
        ] do
      say(view, typed, "m-" <> act)
      render_async(view)
      path = "/peer/v1/operator/threads/larkspur-lead/act/" <> act
      assert_received {:posted, ^path, _body}
      refute has_element?(view, "#composer-error")
    end

    render_click(view, "inspect_tab", %{"tab" => "ledger"})
    assert has_element?(view, "#inspector-tabs-ledger")
    refute has_element?(view, "#inspector-tabs-context")
  end

  test "an Ontic that shares the whole thread but takes no command yet says where they work", %{
    conn: conn
  } do
    annex!(%{"whole" => true, "takes" => ~w(files activity)})
    {view, _stream} = open!(conn)
    say(view, "/btw why", "m-1")
    assert has_element?(view, "#composer-error", "That command works on annex")
    refute_received {:posted, _, _}
  end

  @tag leak: 18
  test "a project that annex closes leaves the open page, and comes back when it opens it", %{
    conn: conn
  } do
    share = annex!()
    {view, stream} = open!(conn)
    share.(false)

    Store.update(
      "annex",
      &%{&1 | snapshot: Map.merge(snapshot(), %{"leads" => [], "agents" => []})}
    )

    send(stream, :close_stream)

    assert eventually(
             fn -> has_element?(view, "#remote-closed", "annex does not share") end,
             2_000
           )

    refute render(view) =~ "The hedge is trimmed."
    refute has_element?(view, "#composer")
    assert Store.page("annex", "larkspur-lead") == nil

    assert_received :refused
    refute_receive :refused, 100

    share.(true)
    Store.update("annex", &%{&1 | snapshot: snapshot()})
    send(view.pid, :fleet_refreshed)
    assert_receive {:stream, _stream}
    assert render(view) =~ "The hedge is trimmed."
    assert has_element?(view, "#composer")
  end

  test "a message kept for a thread that annex closed is not tried for ever, and keeps its text",
       %{conn: conn} do
    share = annex!()
    share.(false)
    place = {"annex", "larkspur-lead"}
    Kept.subscribe(place)
    Kept.keep(place, "m-9", "Trim it again")
    assert_received {:kept, ^place, {:said, _entry}}
    drain = fn -> Oban.drain_queue(queue: :delivery, with_scheduled: true) end
    drain.()
    assert_received {:kept, ^place, {:said, %{kept: "Not sent. This link is for work only."}}}

    # Oban deletes a job that ended a minute ago. This one is there after it, and is not sent.
    ended = DateTime.add(DateTime.utc_now(), -120)
    Ontic.Repo.update_all(Oban.Job, set: [cancelled_at: ended, completed_at: ended])
    Oban.Engine.prune_jobs(Oban.config(), Oban.Job, max_age: 60, limit: 100)
    share.(true)
    drain.()
    refute_received {:posted, _, _}
    share.(false)
    refute Kept.waiting?(place)
    assert [%{text: "Trim it again"}] = Kept.entries(place)

    {:ok, view, _html} = live(conn, @path)

    assert eventually(
             fn ->
               has_element?(view, "#remote-closed") and
                 has_element?(view, "#entries", "Trim it again")
             end,
             2_000
           )

    assert {:ok, "Trim it again"} = Kept.cancel("m-9")
    assert Kept.entries(place) == []
    assert Kept.cancel("m-9") == :gone
  end
end
