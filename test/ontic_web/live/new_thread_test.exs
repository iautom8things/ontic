defmodule OnticWeb.NewThreadTest do
  use OnticWeb.ConnCase, async: true, group: :logins
  @moduletag :web_threads
  import Phoenix.LiveViewTest
  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.FleetStub

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    Ontic.ToolsHelpers.seed!()
    :ok
  end

  @tag spec: "ontic.web.threads.req.new_thread"
  test "machines require an enabled online peer and a domain in focus" do
    FleetStub.peer!("office", %{status: :online})
    FleetStub.peer!("home", %{status: :online, allowed_domains: [:personal]})
    FleetStub.peer!("down")
    FleetStub.peer!("disabled", %{status: :online, enabled: false})
    assert Remote.thread_machines(:all) == ["home", "office"]
    assert Remote.thread_machines(:work) == ["office"]
    assert Remote.thread_machines(:personal) == ["home"]
    assert Remote.thread_machines({:space, "here"}) == []
  end

  @tag spec: "ontic.web.threads.req.new_thread"
  test "the local choice opens a local chat with a peer online", %{conn: conn} do
    online!()
    {:ok, view, _} = live(conn, ~p"/threads")
    view |> element("#threads-new-thread") |> render_click()

    assert {:error, {:live_redirect, %{to: "/chat/" <> id}}} =
             view |> element("#new-thread-local") |> render_click()

    assert Ontic.Threads.get(id).project_id == nil
    refute_received {:created, _}
  end

  @tag spec: "ontic.web.threads.req.new_where"
  test "a new thread names its project, login and machine and warns when they do not fit", %{
    conn: conn
  } do
    id = online!()
    {:ok, work} = Ontic.Projects.create(:owner, %{name: "Green", slug: "green", domain: :work})
    {:ok, _pm} = Ontic.Projects.Lead.ensure(:owner, work)
    {:ok, thread} = Ontic.Threads.create_standalone(%{}, by: :owner)
    {:ok, view, _} = live(conn, ~p"/chat/#{thread.id}")
    render_async(view)

    assert has_element?(view, "#new-where-project-button", "No project")
    assert has_element?(view, "#new-where-login")
    assert has_element?(view, "#new-where-machine-button", Ontic.Instances.name())
    refute has_element?(view, "#new-where-warning")

    # It says how busy a machine is that says so, and picks none by itself.
    Ontic.Fleet.Store.update("office", fn peer ->
      load = %{"load1" => 8.0, "cores" => 16}
      %{peer | snapshot: Map.put(peer[:snapshot] || %{}, "host_load", load)}
    end)

    {:ok, busy, _} = live(conn, ~p"/chat/#{thread.id}")
    render_async(busy)
    assert has_element?(busy, "#new-where-machine-office", "0.50× load")
    refute has_element?(busy, "#new-where-machine-here [data-load]")
    refute has_element?(busy, "#new-where-machine-auto")

    view |> element("#new-where-project-#{work.id}") |> render_click()
    "/chat/" <> in_project = assert_patch(view)
    assert %{project_id: project_id} = record = Ontic.Threads.get(in_project)
    assert project_id == work.id
    assert has_element?(view, "#new-where-project-button", "Green")

    # A login of its own. Every test that starts a thread holds the row of the shared one until it
    # ends, so a change of that row would wait for all of them.
    own = Ecto.UUID.generate()
    record = Ontic.Repo.update!(Ecto.Changeset.change(record, profile: own))
    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {record.harness, own}, :personal)

    {:ok, view, _} = live(conn, ~p"/chat/#{in_project}")
    assert has_element?(view, "#new-where-warning", "Green is Work, but this login is Personal.")

    # Another machine asks for the project there.
    view |> element("#new-where-machine-office") |> render_click()
    expected = "/instances/office/chat/" <> id

    assert {:error, {:live_redirect, %{to: ^expected}}} =
             view |> element("#new-thread-choice-1") |> render_click()

    # Its first message names a thread, and the line leaves.
    {:ok, _} = Ontic.Threads.name_from_message(record, "Fix the invoice")
    {:ok, view, _} = live(conn, ~p"/chat/#{in_project}")
    refute has_element?(view, "#new-where")
  end

  defp online! do
    owner = self()
    id = Ecto.UUID.generate()

    FleetStub.online!("office", FleetStub.snapshot(), fn conn ->
      case {conn.method, conn.request_path} do
        {"GET", "/peer/v1/operator/threads"} ->
          assert conn.query_string == "domains=work"

          Req.Test.json(conn, %{
            choices: [
              %{name: "Standalone", project: nil, domain: "work"},
              %{name: "Office", project: "office", domain: "work"},
              %{name: "Home", project: "home", domain: "personal"}
            ]
          })

        {"POST", "/peer/v1/operator/threads"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(owner, {:created, Jason.decode!(body)})
          Req.Test.json(conn, %{slug: id, path: "/wrong"})
      end
    end)

    id
  end

  @tag spec: "ontic.web.threads.req.new_thread"
  test "the rail opens a peer project on that machine only", %{conn: conn} do
    id = online!()
    count = Ontic.Repo.aggregate(Ontic.Threads.Thread, :count)
    {:ok, view, _} = live(conn, ~p"/threads")
    view |> element("#rail-new-thread") |> render_click()
    assert has_element?(view, "#shell-new-thread-sheet[data-follow] #new-thread-local")
    view |> element("#new-thread-peer-office") |> render_click()

    assert has_element?(
             view,
             ~s(#new-thread-choice-0[type=button][aria-label="Standalone, Work"]),
             "Standalone"
           )

    refute has_element?(view, "#new-thread-choice-2")
    expected = "/instances/office/chat/" <> id

    assert {:error, {:live_redirect, %{to: ^expected}}} =
             view |> element("#new-thread-choice-1") |> render_click()

    assert_received {:created, %{"domains" => "work", "project" => "office"}}
    assert Ontic.Repo.aggregate(Ontic.Threads.Thread, :count) == count
  end

  @tag spec: "ontic.web.threads.req.new_thread"
  test "a stale choice cannot cross a grant change or fall back locally", %{conn: conn} do
    online!()
    {:ok, view, _} = live(conn, ~p"/threads")
    view |> element("#threads-new-thread") |> render_click()
    view |> element("#new-thread-peer-office") |> render_click()
    Store.update("office", &%{&1 | allowed_domains: [:personal]})
    view |> element("#new-thread-choice-0") |> render_click()
    assert has_element?(view, "#new-thread-refused")
    Store.update("office", &%{&1 | status: :offline})
    view |> element("#new-thread-choice-0") |> render_click()
    assert has_element?(view, "#new-thread-failed", "office is offline")
    refute_received {:created, _}
  end

  @tag spec: "ontic.web.threads.req.new_thread"
  @tag spec: "ontic.domains.req.focus_never_fences"
  test "a focus narrows the projects and never hides a chat on the login a machine has" do
    owner = self()

    FleetStub.online!("office", FleetStub.snapshot(), fn conn ->
      if conn.method == "POST" do
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(owner, {:created, Jason.decode!(body)})
        Req.Test.json(conn, %{slug: Ecto.UUID.generate()})
      else
        Req.Test.json(conn, %{
          choices: [
            %{name: "Standalone", project: nil, domain: "work"},
            %{name: "Office", project: "office", domain: "work"}
          ]
        })
      end
    end)

    Store.update("office", &%{&1 | allowed_domains: [:work, :personal]})
    assert {:ok, [%{project: nil} = chat]} = Remote.thread_choices("office", :personal)
    assert {:ok, _path} = Remote.create_thread("office", :personal, chat)
    assert_received {:created, %{"domains" => "work"}}
  end

  @tag spec: "ontic.web.threads.req.new_thread"
  test "neither choice listing nor creation follows a redirect" do
    owner = self()

    FleetStub.online!("office", FleetStub.snapshot(), fn conn ->
      send(owner, {:request, conn.method, conn.request_path})

      if conn.request_path == "/peer/v1/operator/threads" do
        conn
        |> Plug.Conn.put_resp_header("location", "/replay")
        |> Plug.Conn.send_resp(if(conn.method == "GET", do: 307, else: 308), "")
      else
        Req.Test.json(conn, %{choices: [], slug: Ecto.UUID.generate()})
      end
    end)

    assert {:error, {:refused, _}} = Remote.thread_choices("office", :work)

    assert {:error, {:refused, _}} =
             Remote.create_thread("office", :work, %{domain: :work, project: nil})

    assert_received {:request, "GET", "/peer/v1/operator/threads"}
    assert_received {:request, "POST", "/peer/v1/operator/threads"}
    refute_received {:request, _, "/replay"}
  end
end
