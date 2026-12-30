defmodule OnticWeb.WholeWordsTest do
  # A card that waits for the owner shows all of what it asks a yes for, with its lists and
  # line breaks, from the agent's tool call to the page (ontic.attention.whole_words).
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.attention.whole_words"

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{Attention, FleetStub, Holds, Tools, ToolsHelpers}
  alias Ontic.Fleet.Remote
  alias OnticWeb.Components.ThreadTrustComponents
  alias OnticWeb.Peer.OperatorController

  @question "Which cut?\n\n1. **Fast**: ship today\n2. Safe: `wait` a week\n\nOne line\nand the next."
  @prompt Enum.map_join(1..20, "\n", &"#{&1}. Check *table* #{&1}")

  setup :register_and_log_in_owner

  setup do
    ToolsHelpers.clean_secrets(%{})
    %{pm: pm} = ToolsHelpers.seed!()
    ctx = Tools.Context.for_session(ToolsHelpers.session!(pm))

    {:ok, %{hold: decision}} =
      Tools.call(ctx, "decisions.ask", %{
        "topic" => "The cut",
        "question" => @question,
        "impact" => "- Users wait\n- <b>Nothing</b> breaks",
        "options" => [%{"label" => "Fast", "summary" => "Today\nat noon"}, "Safe"]
      })

    {:ok, %{hold: routine}} =
      Tools.call(ctx, "routines.propose", %{
        "name" => "Check the backup",
        "prompt" => @prompt,
        "cron" => "0 7 * * *",
        "reason" => "It finds:\n\n- lost rows\n- old rows"
      })

    %{decision: decision, routine: routine}
  end

  defp shows_all(view, decision, routine) do
    assert eventually(fn -> has_element?(view, decision <> "-question") end, 5_000)
    assert has_element?(view, decision <> "-question ol > li:nth-child(1) strong", "Fast")
    assert has_element?(view, decision <> "-question ol > li:nth-child(2) code", "wait")
    assert has_element?(view, decision <> "-question p br")
    assert has_element?(view, decision <> "-impact ul > li:nth-child(2)", "<b>Nothing</b> breaks")
    assert view |> element(decision <> " li.whitespace-pre-line") |> render() =~ "Today\nat noon"

    # The instructions go to the agent word for word, so they stay as written.
    assert has_element?(view, routine <> "-reason ul > li:nth-child(2)", "old rows")
    prompt = view |> element(routine <> "-prompt.whitespace-pre-wrap") |> render()
    assert prompt =~ "1. Check *table* 1\n2. Check *table* 2\n"
    assert has_element?(view, routine <> "-prompt-rest.hidden", "20. Check *table* 20")
    assert has_element?(view, routine <> "-prompt-all[aria-expanded=false]", "Show all")
    refute has_element?(view, routine <> " [class*=line-clamp-3]")
  end

  test "in its thread and on Home", %{conn: conn, decision: decision, routine: routine} do
    assert %{payload: %{"question" => @question}} = Holds.get(decision)
    assert %{payload: %{"prompt" => @prompt}} = Holds.get(routine)

    {:ok, thread, _html} = live(conn, ~p"/chat/triage-pm")
    decided = open_item(thread, "#decision-ask-" <> decision)
    shows_all(thread, decided, open_item(thread, "#routine-proposal-" <> routine))

    {:ok, home, _html} = live(conn, ~p"/")
    shows_all(home, "#object-decision-" <> decision, "#object-routine-prop-" <> routine)
    folded_takes_no_yes(home, "routine-prop-" <> routine, "#object-routine-prop-" <> routine)
  end

  test "beside a worker and in the ledger", %{decision: decision, routine: routine} do
    holds = [Holds.get(decision), Holds.get(routine)]

    message = %{
      Holds.get(routine)
      | id: "m-1",
        kind: :cross_domain,
        payload: %{"text" => @prompt}
    }

    [asked, runs] = Enum.map(holds, & &1.id)

    strip =
      render_component(&ThreadTrustComponents.inline_hold_strip/1,
        id: "strip",
        holds: [message | holds]
      )

    assert text_of(strip, "#strip-question-#{asked} ol > li:nth-child(1) strong") == "Fast"
    assert text_of(strip, "#strip-impact-#{asked} ul > li:nth-child(1)") == "Users wait"
    assert text_of(strip, "#strip-prompt-#{runs}") =~ @prompt
    assert text_of(strip, "#strip-text-m-1") =~ @prompt
    assert text_of(strip, "#strip-prompt-#{runs}-all") =~ "Show all"

    ledger =
      render_component(&ThreadTrustComponents.inspector_ledger/1, %{
        ledger: %{
          proposals: [],
          holds: [message | holds],
          hold_workers: %{},
          commitments: [],
          decisions: []
        },
        guard: %{watches: [], pr_watches_list: [], routines_list: [], total: 0},
        thread: nil,
        now: DateTime.utc_now()
      })

    assert text_of(ledger, "#ledger-decision-ask-#{asked}-question ol > li:nth-child(1) strong") ==
             "Fast"

    assert text_of(ledger, "#ledger-decision-ask-#{asked}-impact ul > li:nth-child(1)") ==
             "Users wait"

    assert text_of(ledger, "#ledger-routine-prompt-#{runs}") =~ @prompt
    assert text_of(ledger, "#ledger-hold-text-m-1") =~ @prompt
    refute strip <> ledger =~ "line-clamp-3"
  end

  # The instructions stand on the open card, so its folded row offers no Approve.
  defp folded_takes_no_yes(view, row, card) do
    view |> element(card <> "-toggle") |> render_click()
    refute has_element?(view, card)
    assert has_element?(view, "#waiting-row-#{row}-open")
    refute has_element?(view, "#waiting-row-#{row} [phx-click=att_approve]")

    view |> element("#waiting-row-#{row}-open") |> render_click()
    assert has_element?(view, card <> "-approve", "Approve routine")
  end

  defp text_of(html, selector),
    do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector) |> LazyHTML.text()

  test "on the card of a linked machine", %{conn: conn, decision: decision, routine: routine} do
    FleetStub.use_stub!(thread_backoff: [20])
    rows = Attention.state(fleet: false).rows

    items =
      for id <- ["decision-" <> decision, "routine-prop-" <> routine] do
        row = Enum.find(rows, &(&1.id == id))
        detail = row |> OperatorController.detail() |> Jason.encode!() |> Jason.decode!()

        %{
          "id" => row.id,
          "kind" => to_string(row.kind),
          "group" => "decide",
          "title" => "Waits",
          # As an older release sends it for a routine.
          "action" => "approve",
          "who" => "Chat",
          "detail" => detail,
          "digest" => Remote.digest(detail)
        }
      end

    FleetStub.online!("annex", Map.put(FleetStub.snapshot(), "waiting", items))
    {:ok, home, _html} = live(conn, ~p"/")

    shows_all(
      home,
      "#object-peer-annex--decision-ask-" <> decision,
      "#object-peer-annex--routine-proposal-" <> routine
    )

    folded_takes_no_yes(
      home,
      "peer-annex--routine-prop-" <> routine,
      "#object-peer-annex--routine-proposal-" <> routine
    )
  end
end
