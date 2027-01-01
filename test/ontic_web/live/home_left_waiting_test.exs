defmodule OnticWeb.HomeLeftWaitingTest do
  # The row of a thread that says it waits on the owner and opened no card, on Home, of this
  # machine and of a linked one.
  # async: false -- the linked machine's store is global
  use OnticWeb.ConnCase, async: false

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, Ledger, Pending, ToolsHelpers}
  alias OnticWeb.Peer.OperatorController

  setup :register_and_log_in_owner

  setup do
    %{pm: pm} = ToolsHelpers.seed!()
    session = ToolsHelpers.session!(pm)

    {:ok, {_change, item}} =
      Ledger.transact({:system, :test}, "A note", fn _change ->
        {:ok,
         Pending.open!({:system, :test}, %{
           kind: :report,
           summary: "Waiting on you whenever you are ready:",
           refs: %{
             "about" => "waits",
             "thread" => "chat:" <> pm.id,
             "session_id" => session.id,
             "more" => "Sign in on pine\nPick a name for the harbor"
           },
           agent_id: pm.id
         })}
      end)

    {:ok, item: item, session: session}
  end

  defp home(conn) do
    {:ok, view, _html} = live(conn, "/")
    render_async(view)
    view
  end

  @tag spec: "ontic.attention.left_waiting"
  test "it shows the sentence and its list, opens the thread and takes Nothing waits", c do
    view = home(c.conn)
    card = "#object-item-" <> c.item.id

    assert has_element?(view, card, "Waiting on you whenever you are ready:")
    assert has_element?(view, card, "Your call")
    assert has_element?(view, card <> "-more li", "Pick a name for the harbor")
    assert has_element?(view, card <> "-open[href='/sessions/#{c.session.id}']", "Open thread")
    refute has_element?(view, card, "Got it")

    view |> element(card <> "-settle", "Nothing waits") |> render_click()
    assert Pending.get(c.item.id).status == :settled
    assert render(view) =~ "Nothing waits."
    refute has_element?(view, card)
  end

  @tag spec: "ontic.attention.left_waiting"
  test "folded, its row says Nothing waits too", c do
    view = home(c.conn)
    row = "item-" <> c.item.id
    render_click(view, "att_toggle", %{"row" => row})
    assert has_element?(view, "#waiting-row-#{row}-settle", "Nothing waits")
  end

  @tag spec: "ontic.attention.left_waiting"
  test "the guess of a linked machine on an older release shows nowhere", c do
    row = Enum.find(Ontic.Attention.state().rows, &(&1.id == "item-" <> c.item.id))
    detail = OperatorController.detail(row)
    {:ok, _item} = Pending.settle(:owner, c.item.id)

    FleetStub.use_stub!()
    id = Ecto.UUID.generate()

    waiting = %{
      "id" => "item-1",
      "group" => "decide",
      "kind" => "note",
      "action" => "got_it",
      "title" => c.item.summary,
      "thread" => id,
      "detail" => detail
    }

    snapshot = %{
      "waiting" => [waiting],
      "workers" => [],
      "projects" => [],
      "agents" => [],
      "capabilities" => %{"home_actions" => true}
    }

    FleetStub.online!("annex", snapshot, &Req.Test.json(&1, %{}))

    view = home(c.conn)
    refute has_element?(view, "#object-peer-annex--item-1")
    refute Enum.any?(Ontic.Attention.state().rows, &(&1.source == :peer))
    assert OnticWeb.InstancesComponents.activity(snapshot).waiting == 0
  end
end
