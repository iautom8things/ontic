defmodule OnticWeb.LinkedHomeButtonsTest do
  # Restart its sessions on an agent's change and Confirm on a digest's routine facts, on the
  # card of a linked machine. operator_home_actions_test.exs has what that machine does.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.attention.remote_home_actions"

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, Ledger, Pending, Repo, ToolsHelpers}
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

    said = %{"home_actions" => true, "operator" => "operator"}
    Ontic.Fleet.Store.update("annex", &put_in(&1.snapshot["capabilities"], said))
    {:ok, view, _html} = live(conn, "/")

    assert {:error, {:live_redirect, %{to: "/instances/annex/chat/operator?diagnose=" <> _ = to}}} =
             view |> element(card <> "-diagnose", "Ask Operator") |> render_click()

    {:ok, _page, _html} = live(conn, to)
    assert_receive {:posted, "/peer/v1/operator/threads/operator/act/diagnose", body}

    assert %{"what" => "Sending routine Waits", "error" => "The clock is gone."} = body["failure"]
    assert ["thread", "triage-pm"] in body["failure"]["records"]
  end

  @tag spec: "ontic.attention.remote_stopped"
  test "Start it again runs the stopped thread there, on the session the row shows", %{conn: conn} do
    stuck = waits("stuck_session", %{"error" => "It did not go on.", "chat_slug" => "triage-pm"})
    annex!([Map.merge(stuck, %{"id" => "stuck-s-9", "action" => "retry"})])
    {:ok, view, _html} = live(conn, "/")

    view
    |> element("#waiting-row-peer-annex--stuck-s-9-start", "Start it again")
    |> render_click()

    render_async(view)

    assert_receive {:posted, "/peer/v1/operator/threads/triage-pm/act/retry",
                    %{"session_id" => "s-9"}}

    # A machine that is only read takes no act.
    Ontic.Fleet.Store.update("annex", &Map.put(&1, :line, true))
    {:ok, view, _html} = live(conn, "/")
    assert has_element?(view, "#waiting-there-annex #object-peer-annex--stuck-s-9")
    refute has_element?(view, "[id$=stuck-s-9-start]")
    refute has_element?(view, "button", "Start it again")
  end

  @tag spec: "ontic.attention.remote_stopped"
  test "Start it again on a stopped worker there goes to its worker", %{conn: conn} do
    detail = %{"error" => "It did not go on.", "chat_slug" => "qy-7", "worker" => true}
    stuck = Map.merge(waits("stuck_session", detail), %{"id" => "stuck-s-8", "action" => "retry"})
    annex!([stuck])
    {:ok, view, _html} = live(conn, "/")

    view
    |> element("#waiting-row-peer-annex--stuck-s-8-start", "Start it again")
    |> render_click()

    render_async(view)
    assert_receive {:posted, "/peer/v1/operator/workers/" <> _, %{"session_id" => "s-8"} = body}
    assert body["ticket_ref"] == "qy-7"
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

  describe "one button for all" do
    @describetag spec: "ontic.attention.linked_batch"

    defp report!(summary, at) do
      {:ok, {_change, item}} =
        Ledger.transact({:system, :test}, summary, fn _change ->
          refs = %{"fact_ids" => [Ecto.UUID.generate()]}
          item = Pending.open!({:system, :test}, %{kind: :report, summary: summary, refs: refs})

          Repo.update_all(from(i in Pending.Item, where: i.id == ^item.id),
            set: [inserted_at: at]
          )

          {:ok, item}
        end)

      item
    end

    defp report(id, at) do
      Map.merge(waits("report", nil), %{
        "id" => id,
        "group" => "thumbs_up",
        "action" => "thumbs_up",
        "at" => DateTime.to_iso8601(at)
      })
    end

    # Annex takes every decision but one on `item-stuck`, and names its change.
    defp takes!(items, more \\ %{}) do
      test = self()
      snapshot = FleetStub.snapshot() |> Map.put("waiting", items) |> Map.merge(more)

      FleetStub.online!("annex", snapshot, fn
        %{method: "POST"} = conn ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          id = Path.basename(conn.request_path)
          body = Jason.decode!(body)
          send(test, {:sent, id, body["decision"], body["change"]})

          if id == "item-stuck",
            do:
              conn
              |> Plug.Conn.put_status(409)
              |> Req.Test.json(%{"error" => "Its report changed."}),
            else: Req.Test.json(conn, %{"outcome" => "decided", "change" => "c-" <> id})

        conn ->
          Plug.Conn.send_resp(conn, 503, "")
      end)
    end

    test "Thumbs up all goes to each machine, what fails stays and says why, and one Undo takes all back",
         %{conn: conn} do
      now = DateTime.utc_now()
      here = report!("The week here", now)
      takes!([report("item-r1", now), report("item-stuck", now)])

      # A machine that is away keeps its rows.
      away = %{FleetStub.snapshot() | "waiting" => [report("item-away", now)]}
      FleetStub.peer!("barn", %{status: :offline, snapshot: away})

      {:ok, view, _html} = live(conn, "/")
      assert has_element?(view, "#waiting-row-peer-barn--item-away")
      assert has_element?(view, "#att-batch-thumbs", "Thumbs up all 3")

      view |> element("#att-batch-thumbs") |> render_click()
      assert Pending.get(here.id).status == :settled
      render_async(view)

      assert_receive {:sent, "item-r1", "thumbs_up", nil}
      assert_receive {:sent, "item-stuck", "thumbs_up", nil}
      refute_received {:sent, "item-away", _decision, _change}

      assert has_element?(
               view,
               "#att-toast-text",
               "Thumbs up on 2 items. 1 item stays and says why."
             )

      assert has_element?(view, "#waiting-row-peer-annex--item-stuck", "Its report changed.")

      view |> element("#att-toast-undo") |> render_click()
      render_async(view)
      assert_receive {:sent, "item-r1", "undo", "c-item-r1"}
      refute_received {:sent, "item-stuck", "undo", _change}
      assert Pending.get(here.id).status == :open
    end

    test "Mark handled and Clear stale send each row what its card would, and only what is old",
         %{conn: conn} do
      old = DateTime.add(DateTime.utc_now(), -5, :day)

      note =
        Map.merge(waits("note", %{}), %{"action" => "got_it", "at" => DateTime.to_iso8601(old)})

      stuck = waits("stuck_session", %{"error" => "It stopped."})
      older = report("item-older", old)

      takes!([
        note,
        stuck,
        older,
        report("item-old", old),
        report("item-new", DateTime.utc_now())
      ])

      {:ok, view, _html} = live(conn, "/")
      assert has_element?(view, "#att-batch-stale", "Clear 2 stale")
      refute has_element?(view, "#batch-stale-older")
      view |> element("#att-batch-stale") |> render_click()
      render_async(view)
      assert_receive {:sent, "item-older", "clear", nil}
      assert_receive {:sent, "item-old", "clear", nil}
      refute_received {:sent, "item-note", _decision, _change}
      refute_received {:sent, "item-new", _decision, _change}
      assert has_element?(view, "#att-toast-text", "Cleared 2 stale items.")

      {:ok, view, _html} = live(conn, "/")
      view |> element("#object-peer-annex--item-note-settle", "Got it") |> render_click()
      render_async(view)
      assert_receive {:sent, "item-note", "settle", nil}
    end

    test "a machine that can't clear old items yet is named, and its rows are not counted",
         %{conn: conn} do
      old = DateTime.add(DateTime.utc_now(), -5, :day)
      for text <- ["One", "Two"], do: report!(text, old)
      takes!([report("item-old", old)], %{"protocol_version" => nil})

      {:ok, view, _html} = live(conn, "/")
      assert has_element?(view, "#att-batch-stale", "Clear 2 stale")
      assert has_element?(view, "#batch-stale-older", "annex needs an update")
      view |> element("#att-batch-stale") |> render_click()
      refute_receive {:sent, _id, _decision, _change}, 20
    end

    test "a machine that is only read is not told to update", %{conn: conn} do
      old = DateTime.add(DateTime.utc_now(), -5, :day)
      for text <- ["One", "Two"], do: report!(text, old)
      takes!([report("item-old", old)])
      Ontic.Fleet.Store.update("annex", &Map.put(&1, :line, true))

      {:ok, view, _html} = live(conn, "/")
      assert has_element?(view, "#att-batch-stale", "Clear 2 stale")
      refute has_element?(view, "#batch-stale-older")
    end
  end
end
