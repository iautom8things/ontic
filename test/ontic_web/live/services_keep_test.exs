defmodule OnticWeb.ServicesKeepTest do
  # A login that another machine keeps, on /settings/services of both and in the drawer of a
  # source on /watches. This machine is homebox. The others only connect to it, for work alone.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.services_keep"

  import Ontic.EventsStub, only: [install!: 1, offer!: 1]
  import Ontic.LineStub
  import Ontic.RuntimeCase, only: [eventually: 1]
  import Phoenix.LiveViewTest

  alias Ontic.{Events, Repo, ToolsHelpers}
  alias Ontic.Events.{Home, Lead, Source}

  setup :register_and_log_in_owner

  setup do
    ToolsHelpers.clean_secrets(%{})
    seeded = ToolsHelpers.seed!()
    ToolsHelpers.put_env(Ontic.Instances.Config, name: "homebox")
    Ontic.TestEnv.put(Ontic.Watches, ready: true)
    links!(["pine", "ridge"])
    seeded
  end

  defp quiet(_wanted, cursor), do: {:ok, %{events: [], cursor: cursor, more?: false}}

  defp services(conn) do
    {:ok, view, _html} = live(conn, ~p"/settings/services")
    render_async(view)
    view
  end

  defp source, do: Repo.get_by!(Source, machine: "", workspace: "northstar")

  defp offer(login) do
    %{
      "provider" => "harbor",
      "workspace" => "northstar",
      "login" => login,
      "principal" => "U-robin",
      "cursor" => %{"at" => 1}
    }
  end

  defp fine("events-page", %{"cursor" => cursor}),
    do: %{"events" => [], "states" => [], "cursor" => cursor, "more" => false}

  defp fine("events-ready", %{"probe" => true}), do: %{"ready" => true}
  defp fine("events-check", %{"filter" => filter}), do: %{"filter" => filter}
  defp fine(_kind, _params), do: %{}

  # The machine answers a question of `kind` when the test says so.
  defp slow!(name, kind, answer) do
    test = self()

    answers!(name, fn
      ^kind, params ->
        send(test, {:slow, self()})

        receive do
          :go -> answer.(params)
        end

      other, params ->
        fine(other, params)
    end)
  end

  defp until(view, selector), do: assert(eventually(fn -> has_element?(view, selector) end))

  # This machine keeps the login of pine, and ridge has it too.
  defp keeps!(pm) do
    offer!(&quiet/2)
    Ontic.TestEnv.put(:events_stub_accounts, %{work: [], personal: []})
    assert {:ok, _} = Home.take("pine", :work, offer("robin"))
    assert {:ok, _} = Home.take("ridge", :work, offer("robin-2"))
    for name <- ["pine", "ridge"], do: answers!(name, &fine/2)
    {:ok, s} = Events.subscribe({:agent, pm.id}, :owner, %{"provider" => "harbor"})
    :ok = Events.read(s.source_id)
    source()
  end

  test "a login is given to another machine, and taken back", %{conn: conn} do
    install!(&quiet/2)
    id = source().id
    personal = Repo.get_by!(Source, domain: :personal, workspace: "home").id
    view = services(conn)
    # The links here are for work alone.
    refute has_element?(view, "#service-keep-" <> personal)

    view |> element("#service-keep-" <> id, "Keep reading while homebox sleeps") |> render_click()
    assert has_element?(view, "#keep-sheet #keep-at-ridge", "ridge")
    answers!("pine", fn "events-offer", _ -> {:error, "pine is not for work."} end)
    view |> element("#keep-at-pine") |> render_click()
    render_async(view)
    assert has_element?(view, "#keep-error", "pine is not for work.")

    answers!("pine", fn "events-offer", _ -> %{"login" => "robin"} end)
    view |> element("#keep-at-pine") |> render_click()
    render_async(view)
    refute has_element?(view, "#keep-sheet")
    assert has_element?(view, "#service-home-" <> id, "pine keeps it")
    refute has_element?(view, "#services-kept")

    away!("pine")
    view |> element("#service-take-back-" <> id) |> render_click()
    render_async(view)
    assert render(view) =~ "turn the login off and on"
    assert %{home: "pine", given: true} = source()

    answers!("pine", fn "events-offer", %{"back" => true} -> %{"stays" => true} end)
    view |> element("#service-take-back-" <> id) |> render_click()
    render_async(view)
    assert has_element?(view, "#service-keep-" <> id)
    assert %{home: "", given: false} = source()
  end

  test "until the other machine answers, the page says that this one reads on", %{conn: conn} do
    install!(&quiet/2)
    view = services(conn)
    view |> element("#service-keep-" <> source().id) |> render_click()
    view |> element("#keep-at-pine") |> render_click()
    render_async(view)
    assert has_element?(view, "#service-home-" <> source().id, "Waits for pine")
    view |> element("#service-take-back-" <> source().id) |> render_click()
    render_async(view)
    assert %{home: ""} = source()
  end

  test "while another machine takes its time, Services works and a second tap does nothing",
       %{conn: conn} do
    install!(&quiet/2)
    id = source().id
    view = services(conn)
    slow!("pine", "events-offer", fn _ -> %{"login" => "robin"} end)

    view |> element("#service-keep-" <> id) |> render_click()
    view |> element("#keep-at-pine") |> render_click()
    assert_receive {:slow, pine}, 5_000
    assert has_element?(view, "#keep-at-pine[disabled]", "Asking pine")
    render_click(view, "keep_at", %{"machine" => "ridge"})
    view |> element("#keep-close") |> render_click()
    refute has_element?(view, "#keep-sheet")
    assert has_element?(view, "#service-keep-#{id}[disabled]", "Asking pine")
    send(pine, :go)
    render_async(view, 5_000)
    assert render(view) =~ "pine keeps this login now."

    slow!("pine", "events-offer", fn %{"off" => true} -> %{"stays" => true} end)
    switch = "#service-switch-harbor-0"
    view |> element(switch) |> render_click()
    assert_receive {:slow, pine}, 5_000
    assert has_element?(view, "#service-asking-" <> id, "Asking pine")
    assert has_element?(view, switch <> "[disabled][aria-checked=true]")

    # The page is closed, and the login is turned off all the same.
    GenServer.stop(view.pid)
    send(pine, :go)
    assert eventually(fn -> match?(%{connected: false, home: ""}, source()) end)
  end

  test "the machine that keeps it shows who reads, and lets another one read",
       %{conn: conn, pm: pm} do
    %{id: id} = keeps!(pm)
    view = services(conn)
    assert has_element?(view, "#service-kept-" <> id, "pine reads, ridge on standby")

    {:ok, view, _html} = live(conn, ~p"/watches?#{%{source: id}}")
    render_async(view)
    assert has_element?(view, "#event-source-readers-" <> id, "pine reads, ridge on standby")
    assert has_element?(view, "#source-sheet #source-machine-pine", "Reads")
    assert has_element?(view, "#source-machine-ridge", "On standby")
    refute has_element?(view, "#source-move-pine, #source-moves")

    # One that cannot read says why, and nothing changes.
    answers!("ridge", fn _kind, _params ->
      %{"signed_out" => "Harbor needs a sign-in on ridge."}
    end)

    view |> element("#source-move-ridge", "Move here") |> render_click()
    render_async(view)
    assert has_element?(view, "#source-error", "Harbor needs a sign-in on ridge.")
    assert has_element?(view, "#source-machine-pine", "Reads")

    answers!("ridge", &fine/2)
    view |> element("#source-move-ridge") |> render_click()
    render_async(view)
    assert has_element?(view, "#source-machine-ridge", "Reads")
    assert has_element?(view, "#source-moves li", "Moved to ridge")
    view |> element("#source-close") |> render_click()
    refute has_element?(view, "#source-sheet")
  end

  test "while another machine takes its time, the drawer closes and opens", %{conn: conn, pm: pm} do
    %{id: id} = keeps!(pm)
    slow!("ridge", "events-ready", fn _ -> %{"ready" => true} end)
    {:ok, view, _html} = live(conn, ~p"/watches?#{%{source: id}}")
    until(view, "#source-move-ridge")
    view |> element("#source-move-ridge") |> render_click()
    assert_receive {:slow, ridge}, 5_000
    assert has_element?(view, "#source-move-ridge[disabled]", "Asking ridge")
    render_click(view, "move_source", %{"machine" => "ridge"})

    view |> element("#source-close") |> render_click()
    refute has_element?(view, "#source-sheet")
    view |> element("#event-source-open-" <> id) |> render_click()
    until(view, "#source-move-ridge[disabled]")
    view |> element("#source-close") |> render_click()

    send(ridge, :go)
    until(view, "#watches-toast")
    assert has_element?(view, "#watches-toast", "ridge reads it now.")
    refute_received {:slow, _ridge}
    assert %{reader: "ridge"} = source()
  end

  test "a machine that sleeps is waited for, and the time in which nobody read is shown",
       %{conn: conn, pm: pm} do
    %{id: id} = keeps!(pm)
    for name <- ["pine", "ridge"], do: away!(name)
    minute = %{DateTime.utc_now() | second: 0, microsecond: {0, 6}}
    for n <- 0..4, do: Lead.check(id, DateTime.add(minute, 60 + n * 15))

    {:ok, view, _html} = live(conn, ~p"/watches")
    render_async(view)
    assert has_element?(view, "#event-source-" <> id, "Waiting on pine")
    refute has_element?(view, "#event-source-" <> id, "pine reads")
    view |> element("#event-source-open-" <> id) |> render_click()
    render_async(view)
    assert has_element?(view, "#source-machine-pine", "Away, and no other machine can read")
    assert has_element?(view, "#source-moves li", "Nobody could read, pine did not answer")
    assert has_element?(view, "#source-moves li", "Since")
  end
end
