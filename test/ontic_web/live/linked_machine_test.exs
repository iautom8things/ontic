defmodule OnticWeb.LinkedMachineTest do
  # The health of a linked machine in its drawer on /instances.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.linked_machine"

  import Phoenix.LiveViewTest

  alias Ontic.FleetStub

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    :ok
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/instances?item=annex")
    render_async(view)
    view
  end

  test "its drawer says how mcpd stands there, and Check now asks it again", %{conn: conn} do
    test = self()
    at = "2026-12-31T03:00:00Z"
    can = %{"machine_check" => true, "mounts" => ["board", "crm"]}
    snapshot = %{"capabilities" => can, "mcpd" => %{"state" => "unreachable", "checked_at" => at}}

    FleetStub.online!("annex", snapshot, fn conn ->
      send(test, {:checks, self(), conn.request_path})

      receive do
        :answer -> Req.Test.json(conn, %{"mcpd" => %{"state" => "connected", "checked_at" => at}})
        :time_out -> Req.Test.transport_error(conn, :timeout)
      end
    end)

    view = open(conn)
    assert has_element?(view, "#peer-sheet-mcpd", "Not answering")
    assert has_element?(view, "#peer-sheet-mounts", "board, crm")

    view |> element("#peer-sheet-check", "Check now") |> render_click()
    assert_receive {:checks, peer, "/peer/v1/operator/machine/check"}
    assert has_element?(view, "#peer-sheet-check[disabled]", "Checking")
    send(peer, :answer)
    render_async(view)
    assert has_element?(view, "#peer-sheet-mcpd", "Connected")

    view |> element("#peer-sheet-check", "Check now") |> render_click()
    assert_receive {:checks, peer, _path}
    send(peer, :time_out)
    render_async(view)
    assert has_element?(view, "#toast-error-text", "annex did not answer. Try again.")
  end

  test "an older Ontic, or one that shows a part of itself, has neither", %{conn: conn} do
    FleetStub.peer!("annex", %{status: :online, snapshot: %{"capabilities" => %{}}})
    view = open(conn)
    assert has_element?(view, "#peer-sheet")
    refute has_element?(view, "#peer-sheet-mcp")
    # A tap that is made up reaches no machine.
    render_click(view, "check-peer", %{"name" => "annex"})
    refute has_element?(view, "#peer-sheet-check")
  end
end
