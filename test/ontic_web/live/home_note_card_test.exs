defmodule OnticWeb.HomeNoteCardTest do
  # What a note on Home offers while it is folded and in its menu, and Check again on the
  # card of a program that failed its check.
  # async: false -- the check writes the global :persistent_term canary cache
  use OnticWeb.ConnCase, async: false

  @moduletag :web_pages

  import Ontic.RuntimeCase, only: [eventually: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{Canary, FleetStub, Ledger, Pending, ToolsHelpers}
  alias Ontic.Jobs.ProtocolCanary

  defmodule HeldCanary do
    @moduledoc false
    # Tells the test that a check runs, and ends with the status the test sends.
    def run(harness, _opts) do
      send(Ontic.Env.get(ProtocolCanary)[:test], {:checking, self()})
      status = receive do: ({:answer, status} -> status)

      %{
        harness: harness,
        status: status,
        version: if(status == :match, do: "0.180.0"),
        differences: if(status == :match, do: [], else: ["no answer within 30 s"]),
        at: DateTime.utc_now()
      }
    end
  end

  setup :register_and_log_in_owner

  setup do
    ToolsHelpers.seed!()
    :persistent_term.erase({Canary, :codex})
    on_exit(fn -> :persistent_term.erase({Canary, :codex}) end)
  end

  defp home(conn) do
    {:ok, view, _html} = live(conn, "/")
    render_async(view)
    view
  end

  defp item!(kind, summary, refs \\ %{}) do
    {:ok, {_change, item}} =
      Ledger.transact({:system, :test}, "A note", fn _change ->
        {:ok, Pending.open!({:system, :test}, %{kind: kind, summary: summary, refs: refs})}
      end)

    item
  end

  defp failed! do
    result = %{harness: :codex, status: :no_answer, version: nil, at: DateTime.utc_now()}
    Canary.Card.keep(Map.put(result, :differences, ["no answer within 30 s"]))
    [item] = Pending.open_for(:protocol_drift, "harness", "codex")
    item
  end

  defp fold(view, id), do: render_click(view, "att_toggle", %{"row" => id})

  defp menu(view, id) do
    render_hook(view, "ctx_open", %{"row" => "waiting-row-" <> id, "x" => 10, "y" => 10})

    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#waiting-ctx [role=menuitem]")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  @tag spec: "ontic.attention.index_primary_actions"
  test "a note starts open, and folded it keeps Got it, on its row and in its menu", %{conn: conn} do
    notes = [
      item!(:unguarded_session, "Bash ran unguarded"),
      item!(:report, "The disk is nearly full", %{"about" => "low_disk"}),
      item!(:message_loop, "Two agents answer each other")
    ]

    move = item!(:thread_move, "Move this thread", %{"thread_id" => Ecto.UUID.generate()})
    view = home(conn)

    for note <- notes do
      row = "item-" <> note.id
      assert has_element?(view, "#waiting-row-#{row}[data-open=true]")
      fold(view, row)
      assert has_element?(view, "#waiting-row-#{row}[data-open=false]")
      assert "Got it" in menu(view, row)
      refute "Check again" in menu(view, row)
      view |> element("#waiting-row-#{row}-settle", "Got it") |> render_click()
      assert Pending.get(note.id).status == :settled
    end

    # A move is answered in its thread.
    fold(view, "item-" <> move.id)
    refute "Got it" in menu(view, "item-" <> move.id)
    refute has_element?(view, "#waiting-row-item-#{move.id}-settle")
  end

  @tag spec: "ontic.attention.index_primary_actions"
  test "a linked machine's note folds to Got it too, and has no Check again", %{conn: conn} do
    FleetStub.use_stub!()
    test = self()

    note = %{
      "id" => "item-1",
      "group" => "decide",
      "kind" => "note",
      "action" => "got_it",
      "title" => "Codex did not start: no answer within 30 s."
    }

    snapshot = %{
      "waiting" => [note],
      "workers" => [],
      "projects" => [],
      "agents" => [],
      "capabilities" => %{"home_actions" => true}
    }

    FleetStub.online!("annex", snapshot, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:asked, Jason.decode!(body)["decision"]})
      Req.Test.json(conn, %{"outcome" => "decided"})
    end)

    view = home(conn)
    row = "peer-annex--item-1"
    assert has_element?(view, "#waiting-row-#{row}[data-open=true]")
    refute has_element?(view, "#object-#{row}-check")
    fold(view, row)
    items = menu(view, row)
    assert "Got it" in items
    refute "Check again" in items

    view |> element("#waiting-row-#{row}-settle", "Got it") |> render_click()
    assert_receive {:asked, "settle"}, 2_000
  end

  @tag spec: "ontic.web.threads.req.linked_move"
  test "a linked machine's ask to move a thread opens its thread, with no Got it", %{conn: conn} do
    FleetStub.use_stub!()
    id = Ecto.UUID.generate()

    ask = %{
      "id" => "item-2",
      "group" => "decide",
      "kind" => "note",
      "title" => "Move this thread into Shed",
      "thread" => id,
      "detail" => %{"in_thread" => true}
    }

    snapshot = %{
      "waiting" => [ask],
      "workers" => [],
      "projects" => [],
      "agents" => [],
      "capabilities" => %{"home_actions" => true}
    }

    FleetStub.online!("annex", snapshot, fn conn -> Req.Test.json(conn, %{}) end)
    view = home(conn)
    card = "#object-peer-annex--item-2"
    assert has_element?(view, card <> "-open[href='/instances/annex/chat/#{id}']", "Open thread")
    refute has_element?(view, card <> "-settle")
    refute has_element?(view, card <> "-note")
  end

  @tag spec: "ontic.attention.flagged_list"
  @tag spec: "ontic.attention.shared_once"
  test "flagged tickets of linked machines stand once in the quiet list, and each takes its flag off there",
       %{conn: conn} do
    FleetStub.use_stub!()
    test = self()

    flagged = fn id, board, more ->
      detail = Map.merge(%{"ref" => id, "board" => board, "marker" => "m1"}, more)

      %{
        "id" => "bw-#{id}-1",
        "group" => "decide",
        "kind" => "bw",
        "title" => "Pick a name for #{id}",
        "detail" => detail,
        "digest" => Ontic.Fleet.Remote.digest(detail)
      }
    end

    snapshot = &%{"waiting" => &1, "workers" => [], "projects" => [], "agents" => []}

    answer = fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:asked, Jason.decode!(body)["decision"]})
      Req.Test.json(conn, %{"outcome" => "decided"})
    end

    shared = flagged.("gd-1", "garden", %{"ask" => true, "question" => "Is Fern right?"})
    FleetStub.online!("annex", snapshot.([shared]), answer)
    line = "#waiting-flagged summary"
    both = snapshot.([shared, flagged.("gd-2", "garden", %{"question" => ""})])
    FleetStub.online!("barn", both, answer)

    view = home(conn)
    assert has_element?(view, line, ~r/2\s+tickets\s+have your label, 1 with a question/)
    refute Enum.any?(Ontic.Attention.state().rows, &(&1.kind == :bw))

    new = "#flagged-peer-annex--bw-gd-1-1"
    assert has_element?(view, new, "gd-1")
    assert has_element?(view, new, "Is Fern right?")
    assert has_element?(view, new <> "-ask_question", "Ask its agent what it needs")
    refute has_element?(view, "#flagged-peer-barn--bw-gd-1-1")
    refute has_element?(view, new <> "-mark_handled")
    assert has_element?(view, "#flagged-peer-barn--bw-gd-2-1-remove_flag")
    refute has_element?(view, "#flagged-peer-barn--bw-gd-2-1-ask_question")

    # Asked, the ticket stays. Its flag taken off, the other machine's copy stays away too.
    view |> element(new <> "-ask_question") |> render_click()
    assert_receive {:asked, "ask_question"}, 2_000
    assert render_async(view) =~ "Asked the agent on annex what it needs."
    view |> element(new <> "-remove_flag:not([disabled])") |> render_click()
    assert_receive {:asked, "remove_flag"}, 2_000
    assert render_async(view) =~ "Your label is off on annex."

    assert [%{data: %{remote_id: "bw-gd-2-1"}}] = Ontic.Attention.state().flagged
    assert has_element?(home(conn), line, ~r/1\s+ticket\s+has your label but no question/)
  end

  @tag spec: "ontic.attention.flagged_list"
  test "the line claims no question for a ticket whose older machine does not say", %{conn: conn} do
    FleetStub.use_stub!()
    detail = %{"ref" => "gd-3", "board" => "garden", "marker" => "m1"}
    digest = Ontic.Fleet.Remote.digest(detail)
    ticket = %{"id" => "bw-gd-3-1", "group" => "decide", "kind" => "bw", "title" => "Pick a name"}
    ticket = Map.merge(ticket, %{"detail" => detail, "digest" => digest})
    snapshot = %{"waiting" => [ticket], "workers" => [], "projects" => [], "agents" => []}
    FleetStub.online!("annex", snapshot, fn conn -> Req.Test.json(conn, %{}) end)

    summary = conn |> home() |> element("#waiting-flagged summary") |> render()
    assert summary =~ ~r/ticket\s+has your label\s*</
  end

  @tag spec: "ontic.harness.claude.req.check_again"
  @tag spec: "ontic.harness.claude.scn.check_again_settles"
  test "Check again runs one check, shows it on every page and settles the card when it passes",
       %{conn: conn} do
    ToolsHelpers.put_env(ProtocolCanary, canary: HeldCanary, test: self())
    # A Codex that is not found any more can still be checked from its card.
    ToolsHelpers.put_env(Ontic.Instances.Config, enabled_harnesses: [:claude])
    item = failed!()
    row = "item-" <> item.id
    button = "#object-#{row}-check"
    [view, other] = [home(conn), home(conn)]

    # From the menu of the folded card, which opens it.
    fold(view, row)
    assert ["Got it", "Check again"] -- menu(view, row) == []
    render_click(view, "att_check", %{"row" => row})
    assert_receive {:checking, check}, 2_000

    for page <- [view, other],
        do:
          assert(
            eventually(fn -> has_element?(page, button <> "[disabled]", "Checking") end, 2_000)
          )

    refute "Check again" in menu(view, row)

    # A second tap starts no second check.
    render_click(other, "att_check", %{"row" => row})
    refute_receive {:checking, _pid}, 100

    # It fails again: the card stays, says when, and can be asked again.
    send(check, {:answer, :no_answer})
    render_async(view, 2_000)
    assert render(view) =~ "Codex still does not start."
    assert Pending.get(item.id).status == :open

    for page <- [view, other],
        do:
          assert(
            eventually(
              fn -> has_element?(page, button <> ":not([disabled])", "Check again") end,
              2_000
            )
          )

    assert has_element?(view, "#object-#{row}-checked", "Last checked")

    # The check goes on when the page that asked for it is gone.
    view |> element(button) |> render_click()
    assert_receive {:checking, check}, 2_000
    GenServer.stop(view.pid)
    send(check, {:answer, :match})

    assert eventually(fn -> Pending.get(item.id).status == :settled end, 2_000)
    assert Pending.get(item.id).receipt == "Codex works again."
    assert eventually(fn -> not has_element?(other, "#waiting-row-" <> row) end, 2_000)
  end
end
