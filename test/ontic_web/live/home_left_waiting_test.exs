defmodule OnticWeb.HomeLeftWaitingTest do
  # The card Ontic opens for a reply that waits on the owner, on Home. The guess behind it shows
  # nowhere, also when a linked machine sends one.
  # async: false -- the linked machine's store is global
  use OnticWeb.ConnCase, async: false

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{FleetStub, Holds, Repo, ToolsHelpers}

  setup :register_and_log_in_owner

  setup do
    %{pm: pm} = ToolsHelpers.seed!()
    session = ToolsHelpers.session!(pm)
    row = %{agent_id: pm.id, session_id: session.id, project_id: session.project_id, turn: 3}
    said = %{says: "Waiting on you:", more: "Sign in on pine\nPick a name for the harbor"}
    {:ok, hold} = Holds.open_left_waiting(row, "Harbor map", said)
    {:ok, hold: hold, session: session, card: "#object-" <> Ontic.Attention.Row.hold_id(hold)}
  end

  defp home(conn) do
    {:ok, view, _html} = live(conn, "/")
    render_async(view)
    view
  end

  @tag spec: "ontic.attention.left_waiting"
  test "it has the sentence, its list and a field, and its thread opens at the reply", c do
    view = home(c.conn)

    for words <- ["Harbor map", "Waiting on you:", "Pick a name for the harbor", "opened no card"],
        do: assert(has_element?(view, c.card, words))

    assert has_element?(view, c.card <> " textarea[placeholder='Your answer']")
    assert has_element?(view, c.card <> "-open[href*='turn=3'][href*='#{c.session.id}']")
    refute has_element?(view, c.card, "Dismiss")

    view
    |> element(c.card <> "-send")
    |> render_click(%{"note" => "Call it Pier nine."})

    assert %{answer: %{"choice" => "Call it Pier nine."}} = Repo.reload!(c.hold)
  end

  @tag spec: "ontic.attention.left_waiting"
  test "Nothing waits takes it off", c do
    view = home(c.conn)
    view |> element(c.card <> "-dismiss", "Nothing waits") |> render_click()
    assert Repo.reload!(c.hold).status == :denied
    assert render(view) =~ "Nothing waits."
    refute has_element?(view, c.card)
  end

  @tag spec: "ontic.attention.left_waiting"
  test "the guess of a linked machine on an older release shows nowhere", c do
    {:ok, _} = Holds.deny(:owner, c.hold, nil)
    FleetStub.use_stub!()

    waiting = %{
      "id" => "item-1",
      "group" => "decide",
      "kind" => "note",
      "action" => "got_it",
      "title" => "Waiting on you whenever you are ready:",
      "thread" => Ecto.UUID.generate(),
      "detail" => %{"waits" => true, "more" => "Sign in on pine"}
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
