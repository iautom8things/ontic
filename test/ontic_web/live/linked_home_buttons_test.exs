defmodule OnticWeb.LinkedHomeButtonsTest do
  # Restart its sessions on an agent's change and Confirm on a digest's routine facts, on the
  # card of a linked machine. operator_home_actions_test.exs has what that machine does.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.attention.remote_home_actions"

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, ToolsHelpers}
  alias Ontic.Fleet.Remote

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    ToolsHelpers.seed!()
    :ok
  end

  defp waits(kind, detail),
    do: %{
      "id" => "item-" <> kind,
      "kind" => kind,
      "group" => "decide",
      "title" => "Waits",
      "who" => "Chat",
      "detail" => detail,
      "digest" => Remote.digest(detail)
    }

  defp annex!(items) do
    test = self()

    snapshot =
      Map.merge(FleetStub.snapshot(), %{
        "waiting" => items,
        "capabilities" => %{"home_actions" => true}
      })

    FleetStub.online!("annex", snapshot, fn conn ->
      case conn.method do
        "POST" ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          body = Jason.decode!(body)
          send(test, {:posted, conn.request_path, body})
          answer = %{"outcome" => "decided"}

          answer =
            if body["decision"] == "confirm", do: Map.put(answer, "change", "c1"), else: answer

          Req.Test.json(conn, answer)

        "GET" ->
          Plug.Conn.send_resp(conn, 503, "")
      end
    end)
  end

  test "both buttons stand on the linked cards, and the cards stay after them", %{conn: conn} do
    annex!([
      waits("agent_changed", %{"restore" => true, "restart" => true}),
      waits("digest", %{"routine" => %{"n" => 3, "held" => %{"conflict" => 2, "odd" => 1}}})
    ])

    {:ok, view, _html} = live(conn, "/")
    change = "#object-peer-annex--item-agent_changed"
    view |> element(change <> "-restart", "Restart its sessions") |> render_click()
    render_async(view)

    assert_receive {:posted, "/peer/v1/operator/approvals/agent_changed/item-agent_changed",
                    %{"decision" => "restart"}}

    assert has_element?(view, "#toast-info-text", "Restart requested on annex.")
    assert has_element?(view, change <> "-settle:not([disabled])")

    digest = "#object-peer-annex--item-digest"
    assert has_element?(view, digest <> "-routine-held", "2 more need you: 2 conflicts.")
    view |> element(digest <> "-routine-confirm", "Confirm 3 facts") |> render_click()
    render_async(view)

    assert_receive {:posted, "/peer/v1/operator/approvals/digest/item-digest",
                    %{"decision" => "confirm"}}

    assert has_element?(view, "#att-toast-text", "Facts confirmed on annex.")
    assert has_element?(view, digest <> "-thumbs_up:not([disabled])")

    view |> element("#att-toast-undo") |> render_click()
    render_async(view)
    assert_receive {:posted, _path, %{"decision" => "undo", "change" => "c1"}}
    assert has_element?(view, "#toast-info-text", "Undone on annex.")
  end

  test "a machine that says nothing of them gets neither button", %{conn: conn} do
    annex!([waits("agent_changed", %{"restore" => true}), waits("digest", nil)])
    {:ok, view, _html} = live(conn, "/")
    assert has_element?(view, "#object-peer-annex--item-agent_changed-settle")
    refute has_element?(view, "#object-peer-annex--item-agent_changed-restart")
    assert has_element?(view, "#object-peer-annex--item-digest-thumbs_up")
    refute has_element?(view, "#object-peer-annex--item-digest-routine")
  end
end
