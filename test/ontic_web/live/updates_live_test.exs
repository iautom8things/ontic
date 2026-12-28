defmodule OnticWeb.UpdatesLiveTest do
  use OnticWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 1]
  alias Ontic.Updates

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.updates"
  setup :register_and_log_in_owner

  def current,
    do: %{
      version: "1.0.0",
      mode: :source,
      sha: "12345678",
      full_sha: "12345678",
      built_at: ~U[2026-12-01 13:00:00Z]
    }

  def check(_), do: %{id: "next", label: "23456789", notes: ["Faster search"]}
  def quiet, do: %{quiet: false, waiting_on: ["1 session still busy"], acceptance_running: false}

  @tag spec: "ontic.web.shell.req.updates"
  test "initial status matches UpdateDot and prerequisite failures explain recovery without Update",
       %{conn: conn} do
    socket = %Phoenix.LiveView.Socket{}
    assert {:ok, page} = OnticWeb.UpdatesLive.mount(%{}, %{}, socket)
    assert {:ok, dot} = OnticWeb.UpdateDot.mount(socket)
    assert dot.assigns.available == (page.assigns.update.phase == :available)
    assert page.assigns.build == Updates.current()

    {:ok, view, _} = live(conn, ~p"/updates")

    for {error, copy} <- [
          controller: "bin/ontic-ship install-controller",
          branch: "main",
          dirty: "tracked files"
        ] do
      send(
        view.pid,
        {:updates, %{Updates.snapshot() | phase: :failed, target: nil, error: error}}
      )

      assert has_element?(view, "#update-failure-message", copy)
      refute has_element?(view, "#apply-update")
    end
  end

  test "the gear and More signal a checked update only, and waiting survives reload", %{
    conn: conn
  } do
    server = start_supervised!({Updates, provider: __MODULE__, name: nil, topic: Updates.topic()})
    Ontic.TestEnv.put(:updates_server, server)
    {:ok, settings, _} = live(conn, ~p"/settings")
    assert has_element?(settings, "#settings-version", "1.0.0")
    {:ok, view, _} = live(conn, ~p"/updates")
    assert has_element?(view, "#update-status", "12345678")
    refute has_element?(view, "[data-update-available]")
    view |> element("#check-updates") |> render_click()
    assert eventually(fn -> has_element?(view, "#apply-update", "Update when quiet") end)
    assert has_element?(view, "#update-quiet", "1 session still busy")
    assert has_element?(view, "#changelog article:first-of-type", "Faster search")
    assert eventually(fn -> has_element?(settings, "#rail-settings [data-update-available]") end)
    assert has_element?(settings, "#more-settings [data-update-available]")
    view |> element("#apply-update") |> render_click()

    assert eventually(fn ->
             has_element?(view, "#update-status[data-phase=waiting_for_quiet]")
           end)

    {:ok, fresh, _} = live(conn, ~p"/updates")
    assert has_element?(fresh, "#update-progress [aria-current=step]", "Wait for quiet")
    refute has_element?(fresh, "[data-update-available]")

    send(
      fresh.pid,
      {:updates, %{Updates.snapshot() | phase: :failed, target: nil, error: :rolled_back}}
    )

    assert has_element?(fresh, "#update-failure-message", "restored")
    assert has_element?(fresh, "#update-failure-diagnose")
  end

  test "the last thing the page shows before Ontic stops for an update is the restart", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, ~p"/updates")
    building = %{Updates.snapshot() | phase: :building, target: check(nil)}
    send(view.pid, {:updates, building})
    assert has_element?(view, "#update-progress [aria-current=step]", "Run checks and build")

    # A stop without an update is no step of it.
    send(view.pid, {:restarting, false})
    assert has_element?(view, "#update-progress [aria-current=step]", "Run checks and build")
    send(view.pid, {:restarting, true})
    assert has_element?(view, "#update-progress [aria-current=step]", "Restart")
    assert has_element?(view, "#update-status[data-phase=restarting]", "Restarting")
  end
end
