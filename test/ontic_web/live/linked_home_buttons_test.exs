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

  @tag spec: "ontic.web.shell.req.diagnose_thread"
  test "Ask Operator on a linked failure leads to the Operator there, with the failure once",
       %{conn: conn} do
    failed = waits("failed_routine", %{"error" => "The clock is gone."})
    annex!([Map.put(failed, "thread", "triage-pm")])
    card = "#object-peer-annex--item-failed_routine"
    {:ok, view, _html} = live(conn, "/")
    refute has_element?(view, card <> "-diagnose")

    said = %{"home_actions" => true, "diagnose" => true, "operator" => "operator"}
    Ontic.Fleet.Store.update("annex", &put_in(&1.snapshot["capabilities"], said))
    {:ok, view, _html} = live(conn, "/")

    assert {:error, {:live_redirect, %{to: "/instances/annex/chat/operator?diagnose=" <> _ = to}}} =
             view |> element(card <> "-diagnose", "Ask Operator") |> render_click()

    {:ok, _page, _html} = live(conn, to)
    assert_receive {:posted, "/peer/v1/operator/threads/operator/act/diagnose", body}

    assert %{"what" => "Sending routine Waits", "error" => "The clock is gone."} = body["failure"]
    assert ["thread", "triage-pm"] in body["failure"]["records"]
  end

  test "Skip stands in the list as on the card, only where that machine takes it", %{conn: conn} do
    skips = Map.put(waits("handover", %{"skip" => true}), "action", "skip")
    plain = Map.merge(waits("handover", %{}), %{"action" => "skip", "id" => "item-plain"})
    annex!([skips, plain])
    {:ok, view, _html} = live(conn, "/")
    refute has_element?(view, "#waiting-row-peer-annex--item-plain-skip")
    view |> element("#waiting-row-peer-annex--item-handover-skip") |> render_click()
    render_async(view)

    assert_receive {:posted, "/peer/v1/operator/approvals/handover/item-handover",
                    %{"decision" => "settle"}}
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
