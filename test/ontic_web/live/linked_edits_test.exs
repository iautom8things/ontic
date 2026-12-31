defmodule OnticWeb.LinkedEditsTest do
  # Wake triggers and flows of a linked machine, changed from the pages here.
  use OnticWeb.ConnCase, async: true

  import Ontic.RuntimeCase, only: [eventually: 1]
  import Phoenix.LiveViewTest

  alias Ontic.FleetStub

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.linked_edits"

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    :ok
  end

  @row "annex--watch-1"

  defp annex!(edits?, answer \\ &Req.Test.json(&1, %{})) do
    test = self()

    snapshot =
      FleetStub.snapshot()
      |> Map.put("pr_watches", [
        %{
          "id" => "watch-1",
          "repo_slug" => "northwind/billing",
          "pr_number" => 314,
          "domain" => "work",
          "target_kind" => "agent",
          "target_ref" => "billing-pm",
          "target_name" => "Billing PM",
          "status" => "active",
          "wake_on" => ["checks_failed"]
        }
      ])
      |> Map.put("flows", [
        %{"id" => "flow-1", "title" => "Audit", "status" => "running", "domain" => "work"}
      ])
      |> Map.update("capabilities", %{}, &Map.put(&1, "owner_edits", edits?))

    FleetStub.online!("annex", snapshot, fn
      %{method: "GET"} = conn ->
        Req.Test.json(conn, %{"pull_requests" => []})

      conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:sent, conn.request_path, Jason.decode!(body)})
        answer.(conn)
    end)
  end

  defp refuse(conn, message),
    do: conn |> Plug.Conn.put_status(409) |> Req.Test.json(%{"error" => message})

  defp prs!(conn) do
    {:ok, view, _html} = live(conn, ~p"/prs")
    render_async(view)
    render_click(view, "ctx_open", %{"row" => "pr-row-" <> @row, "x" => 1, "y" => 1})
    view
  end

  test "triggers of a linked watch are saved there", %{
    conn: conn
  } do
    annex!(true)
    view = prs!(conn)
    assert has_element?(view, "#prs-ctx", "Stop watching")
    assert has_element?(view, "#prs-ctx", "Edit triggers")

    render_click(view, "edit_wake_on", %{"id" => @row})
    render_submit(view, "save_wake_on", %{"wake_on_present" => "1", "wake_on" => ["merged"]})

    assert_receive {:sent, "/peer/v1/operator/pr_watches/wake_on",
                    %{"watch_id" => "watch-1", "wake_on" => ["merged"]}}

    assert eventually(fn -> render(view) =~ "Saved wake settings on annex." end)
    refute has_element?(view, "#wake-on-sheet")
  end

  test "a refusal stays in the sheet", %{conn: conn} do
    annex!(true, &refuse(&1, "That pull request watch is no longer active."))
    view = prs!(conn)
    render_click(view, "edit_wake_on", %{"id" => @row})
    render_submit(view, "save_wake_on", %{"wake_on_present" => "1", "wake_on" => ["merged"]})
    assert eventually(fn -> has_element?(view, "#wake-on-refusal", "no longer active") end)
  end

  test "a flow is cancelled there, and one that is over is no success", %{conn: conn} do
    annex!(true, &refuse(&1, "That flow already finished."))
    {:ok, view, _html} = live(conn, ~p"/workers")
    render_async(view)

    view |> element("[id$=-cancel][phx-value-id=flow-1]") |> render_click()
    assert_receive {:sent, "/peer/v1/operator/flows/cancel", %{"flow_id" => "flow-1"}}
    assert eventually(fn -> has_element?(view, "#toast-error", "That flow already finished.") end)
  end

  test "a machine on an older Ontic shows neither control", %{conn: conn} do
    annex!(false)
    view = prs!(conn)
    assert has_element?(view, "#prs-ctx", "Stop watching")
    refute has_element?(view, "#prs-ctx", "Edit triggers")

    {:ok, view, _html} = live(conn, ~p"/workers")
    render_async(view)
    assert has_element?(view, "[phx-value-id=flow-1]")
    refute has_element?(view, "[id$=-cancel][phx-value-id=flow-1]")
  end
end
