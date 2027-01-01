defmodule OnticWeb.LinkedQuestionsTest do
  # A question, a decision and a routine that wait on another of the owner's
  # machines show their words and take an answer on Home, in their thread and
  # behind the orange count.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.attention.remote_approvals"

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{FleetStub, ToolsHelpers}
  alias Ontic.Fleet.{Remote, Store}
  alias OnticWeb.ThreadLive.Home

  @slug "0193a0a0-0000-7000-8000-0000000000c3"
  @path "/instances/annex/chat/" <> @slug

  setup :register_and_log_in_owner

  setup do
    # annex answers no page here. A quick retry redraws faster than the test can read.
    FleetStub.use_stub!(thread_backoff: [5_000])
    ToolsHelpers.seed!()
    :ok
  end

  @payloads %{
    "decision_ask" => %{
      "topic" => "Old backups",
      "question" => "Delete them, or move them?",
      "recommendation" => "Move them",
      "options" => [%{"label" => "Move them", "summary" => "2 dollars"}, "Delete them"]
    },
    "question" => %{
      "questions" => [
        %{
          "id" => "color",
          "question" => "Which color?",
          "options" => [%{"label" => "Red"}, %{"label" => "Blue"}],
          "other" => true
        }
      ]
    },
    "routine_proposal" => %{
      "name" => "Check the backup",
      "cron" => "0 7 * * *",
      "prompt" => "Compare the row counts.",
      "reason" => "A broken one is found the same day."
    }
  }

  @ids %{
    "decision_ask" => "decision-h-31",
    "question" => "question-h-32",
    "routine_proposal" => "routine-prop-h-33"
  }

  # The session that asked has ended, so only the thread's slug finds it.
  defp item(kind) do
    id = @ids[kind]
    ref = "h-" <> (id |> String.split("-") |> List.last())
    detail = %{"hold" => %{"ref" => ref, "kind" => kind, "payload" => @payloads[kind]}}

    %{
      "id" => id,
      "kind" => kind,
      "group" => "decide",
      "title" => "Waits",
      "who" => "Chat",
      "session_id" => "an-ended-session",
      "thread" => @slug,
      "detail" => detail,
      "digest" => Remote.digest(detail)
    }
  end

  defp annex!(items, reply \\ &Req.Test.json(&1, %{"outcome" => "decided"})) do
    test = self()

    agents =
      for {slug, name} <- [{@slug, "Restore test"}, {"another", "Another"}],
          do: %{
            "slug" => slug,
            "name" => name,
            "session_id" => "s-" <> slug,
            "presence" => "idle",
            "open" => true
          }

    snapshot = Map.merge(FleetStub.snapshot(), %{"waiting" => items, "agents" => agents})

    FleetStub.online!("annex", snapshot, fn conn ->
      case conn.method do
        "POST" ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test, {:posted, conn.request_path, Jason.decode!(body)})
          reply.(conn)

        "GET" ->
          Plug.Conn.send_resp(conn, 503, "")
      end
    end)
  end

  test "a decision shows its words, thread and machine, and is answered in each place", %{
    conn: conn
  } do
    annex!([item("decision_ask")])
    count = "#act-peer-thread-annex--" <> @slug

    places = [
      {"/", "#object-peer-annex--decision-ask-h-31", fn _view -> :ok end},
      {@path, "#wb-object-peer-annex--decision-ask-h-31",
       &open_item(&1, "#object-peer-annex--decision-ask-h-31")},
      {"/settings", "#act-object-peer-annex--decision-ask-h-31",
       &(&1 |> element(count) |> render_click())}
    ]

    for {path, card, open} <- places do
      {:ok, view, _html} = live(conn, path)
      open.(view)

      for words <- [
            "Old backups",
            "annex/h-31",
            "Delete them, or move them?",
            "Recommended choice · Move them"
          ],
          do: assert(has_element?(view, card, words))

      assert has_element?(view, card <> " [data-instance=annex]")
      assert has_element?(view, "*", "Restore test")
      # A picture or a file for the words goes to the thread of the card.
      assert has_element?(view, card <> "-words[data-files='#{@path}/files']")
      view |> element(card <> "-opt-1", "Delete them") |> render_click()
      render_async(view)

      digest = item("decision_ask")["digest"]

      assert_receive {:posted, "/peer/v1/operator/approvals/decision_ask/decision-h-31",
                      %{"decision" => "decide", "choice" => "Delete them", "digest" => ^digest}}

      assert has_element?(view, "#toast-info-text", "Decision recorded on annex.")
    end
  end

  @tag spec: "ontic.attention.own_words"
  test "a decision has Dismiss and Open thread on Home, and no link to its own thread", %{
    conn: conn
  } do
    card = "#object-peer-annex--decision-ask-h-31"
    annex!([item("decision_ask")])

    {:ok, view, _html} = live(conn, @path)
    opened = open_item(view, card)
    assert has_element?(view, opened <> "-dismiss", "Dismiss")
    refute has_element?(view, opened <> "-open")

    {:ok, view, _html} = live(conn, "/")
    assert has_element?(view, card <> "-dismiss", "Dismiss")
    view |> element(card <> "-open", "Open thread") |> render_click()
    assert_redirect(view, @path)
  end

  @tag spec: "ontic.attention.decision_undo"
  test "a machine that keeps an answer offers Undo, here and on every page", %{conn: conn} do
    card = "#object-peer-annex--decision-ask-h-31"
    annex!([item("decision_ask")], &Req.Test.json(&1, %{"outcome" => "kept"}))

    for {path, card, answered} <- [
          {"/", card, "#waiting-row-peer-annex--decision-h-31-answered"},
          {@path, "#wb-object-peer-annex--decision-ask-h-31",
           "#wb-object-peer-annex--decision-ask-h-31-answered"}
        ] do
      {:ok, view, _html} = live(conn, path)
      if path == @path, do: open_item(view, "#object-peer-annex--decision-ask-h-31")
      view |> element(card <> "-opt-1", "Delete them") |> render_click()
      render_async(view)
      assert_receive {:posted, _path, %{"decision" => "decide"}}
      assert has_element?(view, answered, "You chose Delete them.")

      view |> element(answered <> "-undo", "Undo") |> render_click()

      assert_receive {:posted, "/peer/v1/operator/approvals/decision_ask/decision-h-31",
                      %{"decision" => "undo"}}
    end

    # Its snapshot tells a page where nobody tapped.
    answer = %{"answer" => %{"choice" => "Move them"}, "answer_at" => DateTime.utc_now()}
    kept = Map.merge(item("decision_ask"), answer)

    Store.update("annex", fn peer ->
      %{peer | snapshot: Map.merge(peer.snapshot, %{"waiting" => [], "answered" => [kept]})}
    end)

    {:ok, home, _html} = live(conn, "/")
    row = "#waiting-row-peer-annex--decision-h-31-answered"
    assert has_element?(home, row, "You chose Move them.")
    assert has_element?(home, row <> "-undo")

    # Once the answer is out the card says it a moment longer, without Undo, and leaves.
    Store.update("annex", &put_in(&1.snapshot["answered"], []))
    :ok = Ontic.Attention.broadcast()
    assert eventually(fn -> not has_element?(home, row <> "-undo") end, 5_000)
    assert eventually(fn -> not has_element?(home, row) end, 5_000)
  end

  test "a question and a routine are answered from Home and from the count", %{conn: conn} do
    annex!([item("question"), item("routine_proposal")])
    {:ok, home, _html} = live(conn, "/")

    home
    |> form("#object-peer-annex--question-h-32-form", %{
      "answers" => %{"0" => %{"pick" => "Blue"}}
    })
    |> render_submit()

    render_async(home)

    assert_receive {:posted, "/peer/v1/operator/approvals/question/question-h-32",
                    %{"decision" => "answer", "answers" => %{"color" => ["Blue"]}}}

    {:ok, view, _html} = live(conn, "/settings")
    view |> element("#act-peer-thread-annex--" <> @slug, "2") |> render_click()
    view |> element("#act-object-peer-annex--question-h-32-dismiss") |> render_click()
    render_async(view)

    assert_receive {:posted, "/peer/v1/operator/approvals/question/question-h-32",
                    %{"decision" => "dismiss"}}

    view |> element("#act-object-peer-annex--routine-proposal-h-33-approve") |> render_click()
    render_async(view)

    assert_receive {:posted, "/peer/v1/operator/approvals/routine_proposal/routine-prop-h-33",
                    %{"decision" => "approve"}}

    refute has_element?(view, "#shell-quick-act-sheet")
  end

  @tag spec: "ontic.attention.own_words"
  test "a note with a yes goes along, and to an older machine as a message", %{conn: conn} do
    annex!([item("routine_proposal")])
    {:ok, view, _html} = live(conn, @path)
    card = open_item(view, "#object-peer-annex--routine-proposal-h-33")
    assert has_element?(view, card <> "-own")

    view |> element(card <> "-approve") |> render_click(%{"note" => "Only on weekdays."})
    render_async(view)

    assert_receive {:posted, "/peer/v1/operator/approvals/routine_proposal/routine-prop-h-33",
                    %{"decision" => "approve", "note" => "Only on weekdays."}}

    refute_received {:posted, "/peer/v1/operator/threads/" <> _, _}

    FleetStub.older!("annex")
    opts = [decision: "approve", note: "Only on weekdays.", slug: @slug]
    target = {:routine_proposal, "routine-prop-h-33"}
    assert {:ok, "noted"} = Remote.decide_approval("annex", target, opts)

    assert_receive {:posted, "/peer/v1/operator/approvals/" <> _,
                    %{"decision" => "approve"} = body}

    refute body["note"]

    assert_receive {:posted, "/peer/v1/operator/threads/" <> _,
                    %{"text" => "Only on weekdays.", "message_id" => _}}
  end

  @tag spec: "ontic.attention.own_words"
  test "a routine has Open thread on Home, and says Dismissed as its button does", %{conn: conn} do
    card = "#object-peer-annex--routine-proposal-h-33"
    annex!([item("routine_proposal")])

    {:ok, view, _html} = live(conn, @path)
    opened = open_item(view, card)
    assert has_element?(view, opened <> "-approve")
    refute has_element?(view, opened <> "-open")

    {:ok, view, _html} = live(conn, "/")
    assert has_element?(view, card <> "-open[href='#{@path}']", "Open thread")
    view |> element(card <> "-dismiss", "Dismiss") |> render_click()
    render_async(view)
    assert has_element?(view, "#toast-info-text", "Dismissed on annex.")
  end

  test "a linked machine's receipt says what the button said" do
    for {decision, kind, text} <- [
          {"settle", :handover, "Skipped on annex."},
          {"settle", :proposal, "Skipped on annex."},
          {"settle", :agent_changed, "Kept the change on annex."},
          {"allow_session", :ask, "Allowed for this session on annex."},
          {"allow_session", :tool_hold, "Allowed in this thread on annex."},
          {"deny", :ask, "Denied on annex."}
        ],
        do: assert(Home.remote_text("decided", decision, kind, "annex") == text)
  end

  test "an answer the other machine did not take stays on the page and says why", %{conn: conn} do
    # A decision waits here for its machine (ontic.attention.kept_answers). A routine does not.
    annex!([item("routine_proposal")], &Req.Test.transport_error(&1, :timeout))
    {:ok, view, _html} = live(conn, @path)
    card = "#object-peer-annex--routine-proposal-h-33"
    opened = open_item(view, card)
    view |> element(opened <> "-approve") |> render_click()
    render_async(view)
    assert has_element?(view, opened <> "-note", "annex did not answer.")
    assert has_element?(view, opened <> "-approve:not([disabled])")

    Store.update("annex", &%{&1 | status: :offline})
    {:ok, home, _html} = live(conn, "/")
    assert has_element?(home, card <> "-approve[disabled]")
    assert has_element?(home, card <> "-note", "once annex answers")
  end

  test "an older machine's bare decision and a newer machine's unknown kind show without an answer",
       %{conn: conn} do
    bare = Map.merge(item("decision_ask"), %{"detail" => nil, "digest" => nil, "thread" => nil})
    bare = %{bare | "session_id" => "s-" <> @slug}

    vote =
      Map.merge(item("question"), %{"id" => "vote-h-40", "kind" => "vote", "group" => "elect"})

    annex!([bare, vote])

    assert Enum.map(Remote.rows(), &{&1.kind, Remote.offered(&1)}) == [
             decision_ask: [],
             other: []
           ]

    {:ok, view, _html} = live(conn, @path)
    bare = open_item(view, "#object-peer-annex--decision-h-31")
    assert has_element?(view, bare <> "-note", "Update Ontic there")
    vote = open_item(view, "#object-peer-annex--vote-h-40")
    assert has_element?(view, vote <> "-note", "Decide this on annex.")

    # Its thread waits, and with nothing to answer here its row has no count to tap.
    assert [%{presence: :waiting, waiting: 0}] = for(%{slug: @slug} = a <- Remote.agents(), do: a)
  end
end
