defmodule OnticWeb.ThreadQuestionTest do
  # An agent's question on its thread: the card takes one answer per
  # question and sends them, or dismisses them, and reads what happened;
  # a compaction's summary opens in a drawer the URL holds.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [await_event: 2, eventually: 2]

  alias Ontic.{FakeHarness, Holds, Repo, Runtime}
  alias Ontic.Runtime.Gate

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    seeded = Ontic.ToolsHelpers.seed!()
    fake = FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    %{s: seeded, log: fake.log}
  end

  @questions [
    %{
      "id" => "Which color should the button be?",
      "header" => "Color",
      "question" => "Which color should the button be?",
      "options" => [
        %{"label" => "Red", "description" => "Warm and loud."},
        %{"label" => "Blue", "description" => nil}
      ],
      "multiple" => false,
      "other" => true,
      "secret" => false
    },
    %{
      "id" => "token",
      "header" => "Token",
      "question" => "Paste the deploy token.",
      "options" => [],
      "multiple" => false,
      "other" => true,
      "secret" => true
    }
  ]

  defp page(conn, path) do
    {:ok, view, _html} = live(conn, path)
    wait(fn -> :sys.get_state(view.pid).socket.assigns[:loading_history] == nil end)
    view
  end

  defp wait(fun), do: assert(eventually(fun, 5_000))

  defp wait_for(view, selector, text \\ nil),
    do: wait(fn -> has_element?(view, selector, text) end)

  defp asked!(conn, s) do
    {:ok, id} = Runtime.start_session(s.pm, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    await_event(id, {:session_started, _})
    view = page(conn, ~p"/chat/triage-pm")

    # The fake harness asks as req-1 for the turn of m-1.
    call = %{
      request_id: "req-1",
      tool: "AskUserQuestion",
      tool_use_id: "toolu_q",
      kind: :question,
      questions: @questions
    }

    {:ask, hold} = Gate.question(call, %{session_id: id})

    view
    |> element("#composer")
    |> render_hook("send", %{"text" => "Ask me\n!approval AskUserQuestion", "message_id" => "m-1"})

    await_event(id, {:approval_requested, %{request_id: "req-1"}})
    card = "#question-" <> hold.ref
    assert has_element?(view, card <> "[data-pill='Answer 2 questions'][data-status=pending]")
    {view, hold, open_item(view, card)}
  end

  @tag spec: "ontic.attention.own_words"
  test "their own words go along with a pick, and answer what they picked nothing for",
       %{conn: conn, s: s, log: log} do
    {view, hold, card} = asked!(conn, s)

    view
    |> element(card <> "-form")
    |> render_submit(%{
      "hold" => hold.id,
      "answers" => %{"1" => %{"password" => "s3cr3t"}},
      "note" => "A dark one"
    })

    answers = %{"Which color should the button be?" => ["A dark one"], "token" => ["s3cr3t"]}
    wait(fn -> FakeHarness.entries(log, "approval") |> Enum.any?(&(&1["answers"] == answers)) end)
    wait_for(view, card <> "-receipt-row-0", "A dark one")
  end

  @tag spec: "ontic.web.threads.req.question_card"
  test "the card asks each question, waits for every answer, sends them and keeps no secret",
       %{conn: conn, s: s, log: log} do
    {view, hold, card} = asked!(conn, s)

    assert has_element?(view, card <> "-lamp", "Your call")
    assert has_element?(view, card <> "-q-0", "Color")
    assert has_element?(view, card <> "-q-0-o-0", "Warm and loud.")
    assert has_element?(view, card <> "-q-0-o-0-input[type=radio][name='answers[0][pick]']")
    # One joined list, their own answer its last row.
    assert has_element?(view, card <> "-q-0-choices > label:first-child", "Red")

    assert has_element?(
             view,
             card <> "-q-0-choices > :last-child #{card}-q-0-other[placeholder='Something else']"
           )

    assert has_element?(view, card <> "-q-1-secret[type=password][name='answers[1][password]']")
    assert has_element?(view, card <> "-q-1-secret-note", "Ontic does not keep it.")
    assert has_element?(view, card <> "-submit[disabled]", "Submit answers")
    # It would leave both of the button's words in one text after a refused send.
    refute has_element?(view, card <> "-submit[phx-disable-with]")
    assert has_element?(view, card <> "-reason", "Answer each question to send.")

    view
    |> element(card <> "-form")
    |> render_submit(%{
      "hold" => hold.id,
      "answers" => %{
        "0" => %{"pick" => "Red", "other" => "Teal"},
        "1" => %{"password" => "s3cr3t"}
      }
    })

    # Their own words beat a pick, and the secret reaches only the harness.
    answers = %{"Which color should the button be?" => ["Teal"], "token" => ["s3cr3t"]}
    wait(fn -> FakeHarness.entries(log, "approval") |> Enum.any?(&(&1["answers"] == answers)) end)

    stored = Holds.get(hold.id)
    assert %{status: :approved} = stored
    assert stored.payload["answers"] == %{"Which color should the button be?" => ["Teal"]}
    refute inspect(Repo.reload!(stored)) =~ "s3cr3t"

    wait_for(view, card <> "-receipt-row-0", "Teal")
    assert has_element?(view, card <> "-receipt-row-1", "Hidden")
    assert has_element?(view, card <> "-receipt-text", "Answered at")
    refute has_element?(view, card <> " form")
    # Settled, the tray names what was asked; the lamp says how it ended.
    assert has_element?(view, card <> "-tray", "2 questions")
    refute has_element?(view, card <> "-tray", "Answer 2 questions")

    single = %Ontic.Holds.Hold{
      kind: :question,
      ref: "h-1",
      status: :approved,
      updated_at: DateTime.utc_now(),
      payload: %{
        "questions" => [
          %{"id" => "w", "header" => "Warning", "question" => "Log a warning on short chunks?"}
        ],
        "answers" => %{"w" => ["No"]}
      }
    }

    doc =
      render_component(&OnticWeb.ObjectComponents.question_object/1,
        hold: single,
        who: "Triage PM"
      )
      |> LazyHTML.from_fragment()

    assert LazyHTML.text(LazyHTML.query(doc, "#question-h-1-tray")) =~ "Warning"
    assert LazyHTML.text(LazyHTML.query(doc, "#question-h-1-receipt-row-0")) =~ "No"
  end

  @tag spec: ["ontic.web.threads.req.question_card", "ontic.web.shell.req.quick_act"]
  test "the sidebar's count takes the answers over another page, and the thread reads them",
       %{conn: conn, s: s, log: log} do
    {thread, hold, card} = asked!(conn, s)
    {:ok, view, _html} = live(conn, ~p"/settings")
    view |> element("#act-thread-row-triage-pm") |> render_click()

    view
    |> element("#act-question-#{hold.ref}-form")
    |> render_submit(%{
      "hold" => hold.id,
      "answers" => %{"0" => %{"pick" => "Red"}, "1" => %{"password" => "s3cr3t"}}
    })

    answers = %{"Which color should the button be?" => ["Red"], "token" => ["s3cr3t"]}
    wait(fn -> FakeHarness.entries(log, "approval") |> Enum.any?(&(&1["answers"] == answers)) end)
    refute has_element?(view, "#shell-quick-act-sheet")
    assert has_element?(view, "#toast-info-text", "Answers sent.")
    wait_for(thread, card <> "-receipt-row-0", "Red")
  end

  @tag spec: ["ontic.web.threads.req.question_card", "ontic.web.threads.req.compact_divider"]
  test "Dismiss refuses the question, and ?compact= opens the summary drawer", %{conn: conn, s: s} do
    {view, hold, card} = asked!(conn, s)

    view |> element(card <> "-dismiss") |> render_click()
    assert %{status: :denied} = Holds.get(hold.id)
    wait_for(view, card <> "-receipt-text", "Dismissed")

    compact = page(conn, ~p"/chat/triage-pm?compact=cb-1")
    render_async(compact)
    assert has_element?(compact, "#compact-drawer-title", "Context compacted")
    wait_for(compact, "#compact-gone", "no longer saved")
    assert has_element?(compact, ~s(#compact-close[href="/chat/triage-pm"]))
  end
end
