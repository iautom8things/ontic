defmodule OnticWeb.KeptAnswersTest do
  # An answer to a card of a machine that is out of reach waits here and goes out once.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.attention.kept_answers"

  import Ontic.RuntimeCase, only: [eventually: 1]
  import Phoenix.LiveViewTest

  alias Ontic.{Attention, FleetStub, Repo, ToolsHelpers}
  alias Ontic.Fleet.{KeptAnswers, Remote, Store}

  @slug "0193a0a0-0000-7000-8000-0000000000c3"
  @card "#object-peer-annex--decision-ask-h-31"
  @row "peer-annex--decision-h-31"
  @path "/peer/v1/operator/approvals/decision_ask/decision-h-31"

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!(thread_backoff: [5_000])
    ToolsHelpers.seed!()
    :ok
  end

  @decision %{
    "topic" => "Old backups",
    "question" => "Delete them, or move them?",
    "options" => [
      "Move them",
      "Delete them",
      %{"label" => "Update first", "act" => %{"do" => "newer"}}
    ]
  }

  @question %{
    "questions" => [
      %{"id" => "color", "question" => "Which color?", "options" => [%{"label" => "Red"}]}
    ]
  }

  defp item(kind \\ "decision_ask", payload \\ @decision, more \\ %{}) do
    {id, ref} =
      if kind == "question", do: {"question-h-32", "h-32"}, else: {"decision-h-31", "h-31"}

    detail = %{"hold" => %{"ref" => ref, "kind" => kind, "payload" => payload}} |> Map.merge(more)

    %{
      "id" => id,
      "kind" => kind,
      "group" => "decide",
      "title" => "Waits",
      "who" => "Chat",
      "thread" => @slug,
      "detail" => detail,
      "digest" => Remote.digest(detail)
    }
  end

  # annex answers each POST with the next of `replies`, and a read of the card with `card`.
  defp annex!(items, replies \\ [], card \\ nil) do
    test = self()
    {:ok, left} = Agent.start_link(fn -> replies end)
    snapshot = Map.merge(FleetStub.snapshot(), %{"waiting" => items, "agents" => []})

    FleetStub.online!("annex", snapshot, fn
      %{method: "POST"} = conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:posted, conn.request_path, Jason.decode!(body)})
        send(test, {:job_at_the_post, job()})

        case Agent.get_and_update(left, &List.pop_at(&1, 0)) do
          :timeout -> Req.Test.transport_error(conn, :timeout)
          {status, json} -> conn |> Plug.Conn.put_status(status) |> Req.Test.json(json)
          nil -> Req.Test.json(conn, %{"outcome" => "decided"})
        end

      conn ->
        if card && String.contains?(conn.request_path, "/holds/"),
          do:
            Req.Test.json(conn, %{"entry" => %{"id" => "e-1", "type" => "held", "item" => card}}),
          else: Plug.Conn.send_resp(conn, 503, "")
    end)
  end

  defp away!, do: Store.update("annex", &%{&1 | status: :offline})
  defp back!, do: Store.update("annex", &%{&1 | status: :online})

  defp job do
    worker = inspect(KeptAnswers)
    Enum.find(Repo.all(Oban.Job), &(&1.worker == worker))
  end

  # As the queue would run it.
  defp run!, do: KeptAnswers.perform(job())

  defp row(id \\ @row), do: Enum.find(Remote.rows(), &(&1.id == id))

  defp answer!(choice, note \\ nil),
    do:
      KeptAnswers.answer(row(),
        decision: "decide",
        choice: choice,
        note: note,
        digest: item()["digest"]
      )

  test "the card says that the answer waits, a new page too, and annex gets it once it is back",
       %{conn: conn} do
    annex!([item()])
    away!()
    {:ok, view, _html} = live(conn, "/")

    assert has_element?(
             view,
             @card,
             "annex is out of reach. Your answer goes out when it is back."
           )

    # What needs annex now stays off: an option that acts, and Dismiss.
    assert has_element?(view, @card <> "-opt-2[disabled]", "Update first")
    assert has_element?(view, @card <> "-dismiss[disabled]")

    view |> element(@card <> "-opt-0", "Move them") |> render_click()
    render_async(view)
    said = "You chose Move them. It goes out when annex is back."
    assert has_element?(view, "#waiting-row-#{@row}", said)
    assert has_element?(view, @card <> " [data-lamp=queued]", "Not sent yet")
    refute_received {:posted, _, _}

    # A restart loses what the store holds, and the job brings it back.
    Store.update("annex", &Map.delete(&1, :kept_answers))
    KeptAnswers.load()
    {:ok, again, _html} = live(conn, "/")
    assert has_element?(again, "#waiting-row-#{@row}", said)
    refute Enum.any?(Attention.state().rows, &(&1.id == @row))

    assert {:snooze, _} = run!()
    refute_received {:posted, _, _}

    back!()
    assert :ok = run!()
    digest = item()["digest"]

    assert_received {:posted, @path,
                     %{"decision" => "decide", "choice" => "Move them", "digest" => ^digest}}

    assert row() == nil
    assert Remote.answered() == []
  end

  test "Take back opens the card again with the note, and nothing goes out", %{conn: conn} do
    annex!([item()])
    away!()
    answer!("Move them", "On Sunday.")
    {:ok, view, _html} = live(conn, "/")
    view |> element("#waiting-row-#{@row}-answered-undo", "Take back") |> render_click()
    assert eventually(fn -> has_element?(view, @card <> "-opt-0") end)
    assert job() == nil
    assert %{data: %{hold: %{answer: %{"note" => "On Sunday."}, answer_at: nil}}} = row()
    assert Attention.state().count > 0
  end

  test "behind a full first page Show more leads to every answer that waits", %{conn: conn} do
    annex!([item()])

    cards =
      for n <- 101..126 do
        item()
        |> Map.put("id", "decision-h-#{n}")
        |> put_in(["detail", "hold", "ref"], "h-#{n}")
      end

    Store.update("annex", &put_in(&1.snapshot["waiting"], cards))
    away!()

    # Two cards stand here already, so 25 are open once three of annex have an answer.
    answered = for n <- 101..103, do: "peer-annex--decision-h-#{n}"
    opts = [decision: "decide", choice: "Move them"]
    for id <- answered, do: assert({:ok, {:waits, _}} = KeptAnswers.answer(row(id), opts))
    assert length(Attention.state().rows) == 25

    {:ok, view, _html} = live(conn, "/")
    shown? = &has_element?(view, "#waiting-row-#{&1}-answered", "It goes out when annex is back.")
    refute Enum.all?(answered, shown?)
    view |> element("#home-more-waiting", "Show 3 more items") |> render_click()
    assert Enum.all?(answered, shown?)
    refute has_element?(view, "#home-more-waiting")
  end

  test "in the thread the card takes the answer too and shows it", %{conn: conn} do
    annex!([item()])
    away!()
    {:ok, view, _html} = live(conn, "/instances/annex/chat/" <> @slug)
    card = open_item(view, @card)
    view |> element(card <> "-opt-0", "Move them") |> render_click()
    render_async(view)
    assert has_element?(view, card <> "-answered", "It goes out when annex is back.")
    view |> element(card <> "-answered-undo", "Take back") |> render_click()
    assert eventually(fn -> has_element?(view, card <> "-opt-0") end)
    assert job() == nil
  end

  defp dialog!(view) do
    target = with_target(view, "#shell-quick-act")
    render_click(target, "open", %{"rows" => ["item:" <> @row], "from" => "home"})
    view
  end

  test "the dialog takes the answer, and comes back with one that was not sent", %{conn: conn} do
    annex!([item()], [{200, %{"outcome" => "already"}}], settled("Delete them"))
    {:ok, view, _html} = live(conn, "/")
    dialog!(view)
    away!()
    :ok = Attention.broadcast()
    choices = "#shell-quick-act-choices #act-object-peer-annex--decision-ask-h-31"
    assert eventually(fn -> has_element?(view, choices <> "-note", "annex is out of reach.") end)
    assert has_element?(view, choices <> "-opt-2[disabled]", "Update first")
    assert has_element?(view, choices <> "-dismiss[disabled]")

    view |> element(choices <> "-opt-0", "Move them") |> render_click()
    assert eventually(fn -> job() != nil end)
    assert eventually(fn -> not has_element?(view, "#shell-quick-act-sheet") end)

    back!()
    assert {:snooze, _} = run!()
    dialog!(view)
    card = "#shell-quick-act-body #act-object-" <> @row
    assert has_element?(view, card, "Your answer was not sent.")
    refute has_element?(view, "#shell-quick-act-choices")
    view |> element(card <> "-seen") |> render_click()
    assert job() == nil
  end

  test "Decisions lists the answer that waits under Answered", %{conn: conn} do
    annex!([item()])
    away!()
    answer!("Move them")
    {:ok, view, _html} = live(conn, "/instances/annex/chat/" <> @slug)
    render_hook(view, "workbench_room", %{"room" => "one"})
    view |> element("#panel-tabs-decisions") |> render_click()
    assert has_element?(view, "#decisions-answered", "It goes out when annex is back.")
    assert has_element?(view, "#decisions-answered [data-state-words=done]", "Not sent yet")
  end

  test "the first answer counts, also against a page that still shows the card open" do
    annex!([item()])
    away!()
    old = row()
    assert {:ok, {:waits, %{"choice" => "Move them"}}} = answer!("Move them")
    opts = [decision: "decide", choice: "Delete them"]
    assert {:ok, {:waits, %{"choice" => "Move them"}}} = KeptAnswers.answer(old, opts)
    back!()
    assert :ok = run!()
    assert_received {:posted, @path, %{"choice" => "Move them"}}
    refute_received {:posted, _, _}
  end

  test "a try with no reply goes again under the same key, and cannot be taken back" do
    annex!([item()], [:timeout, {200, %{"outcome" => "kept"}}], item())
    answer!("Move them")
    assert [%{data: %{hold: %{answer: %{"tried" => true}}}}] = Remote.answered()
    assert {:error, :decided} = KeptAnswers.take_back("annex", @row)
    assert :ok = run!()
    assert_received {:posted, @path, %{"idempotency_key" => key}}
    assert_received {:posted, @path, %{"idempotency_key" => ^key}}
    # annex holds it for its few seconds now, so Undo goes there.
    assert [%{data: %{hold: %{answer: answer}}}] = Remote.answered()
    refute is_map_key(answer, "for")
    assert :none = KeptAnswers.take_back("annex", @row)
  end

  test "the answer is written down before the first try, and gone once it arrived" do
    annex!([item()])
    assert {:ok, "decided"} = answer!("Move them")
    assert_received {:job_at_the_post, %{args: %{"state" => "tried"}}}
    assert job() == nil
  end

  test "of two taps at once one counts, and the card says which" do
    annex!([item()])
    away!()
    row = row()

    said =
      ["Move them", "Delete them"]
      |> Task.async_stream(&KeptAnswers.answer(row, decision: "decide", choice: &1))
      |> Enum.map(fn {:ok, {:ok, {:waits, answer}}} -> answer["choice"] end)

    assert [choice] = Enum.uniq(said)

    assert [%{args: %{"opts" => %{"choice" => ^choice}}}] =
             Enum.filter(Repo.all(Oban.Job), &(&1.worker == inspect(KeptAnswers)))

    assert [%{data: %{hold: %{answer: %{"choice" => ^choice}}}}] = Remote.answered()
  end

  test "one that may have arrived is not sent again once annex forgot its key" do
    annex!([item()], [:timeout], item())
    answer!("Move them", "On Sunday.")
    assert_received {:posted, _, _}
    long_ago = DateTime.utc_now() |> DateTime.add(-10, :minute) |> DateTime.to_iso8601()
    job = job()
    Repo.update!(Ecto.Changeset.change(job, args: %{job.args | "tried_at" => long_ago}))
    assert {:snooze, _} = run!()
    refute_received {:posted, _, _}
    assert %{"note" => "On Sunday.", "why" => why} = row().data.hold.answer
    assert why == "annex did not reply to your answer, and the question is still open there."
    assert Attention.counts?(row())
  end

  test "a card that changed while the answer was on its way gets no answer to the new question" do
    changed = item("decision_ask", Map.put(@decision, "impact", "The old ones are gone."))
    annex!([item()], [:timeout, {409, %{"error" => Remote.changed_words()}}], changed)
    answer!("Move them")
    Store.update("annex", &put_in(&1.snapshot["waiting"], [changed]))
    assert {:snooze, _} = run!()
    first = item()["digest"]
    assert_received {:posted, _, %{"digest" => ^first}}
    assert_received {:posted, _, %{"digest" => ^first}}
    assert %{"why" => "The question changed." <> _} = row().data.hold.answer
  end

  test "an answer on a page that shows an older question is not kept" do
    annex!([item()])
    away!()
    old = row()
    changed = item("decision_ask", %{@decision | "question" => "Delete all of them?"})
    Store.update("annex", &put_in(&1.snapshot["waiting"], [changed]))
    opts = [decision: "decide", choice: "Move them"]
    assert {:error, {:refused, _changed}} = KeptAnswers.answer(old, opts)
    assert job() == nil
  end

  test "words that may hold a secret are never written down" do
    annex!([item()])
    away!()
    Ontic.TestEnv.put(Ontic.Secrets, impl: Ontic.Secrets.Builtin)
    words = "Use ghp_" <> String.duplicate("a1B2", 9)
    assert {:error, {:refused, "It may hold a secret" <> _}} = answer!("Move them", words)
    assert job() == nil
  end

  test "Take back wins over a job that began, and not over one that sent" do
    annex!([item()], [:timeout])
    away!()
    answer!("Move them")
    began = job()
    assert {:ok, "undone"} = KeptAnswers.take_back("annex", @row)
    back!()
    assert :ok = KeptAnswers.perform(began)
    refute_received {:posted, _, _}

    away!()
    answer!("Delete them")
    back!()
    assert {:snooze, _} = run!()
    assert {:error, :decided} = KeptAnswers.take_back("annex", @row)
  end

  test "the same choice with another note is another answer" do
    there = put_in(settled("Move them"), ["settled", "said", "decision", "note"], "Today.")
    annex!([item()], [{200, %{"outcome" => "already"}}], there)
    away!()
    answer!("Move them", "On Sunday.")
    back!()
    assert {:snooze, _} = run!()
    assert %{data: %{unsent?: true}} = row()
  end

  defp settled(choice) do
    Map.put(item(), "settled", %{
      "status" => "approved",
      "result" => "Decided: #{choice}.",
      "said" => %{"decision" => %{"choice" => choice}}
    })
  end

  test "settled there before: nothing counts twice, and the owner hears it until they saw it",
       %{conn: conn} do
    annex!([item()], [{200, %{"outcome" => "already"}}], settled("Delete them"))
    away!()
    answer!("Move them", "On Sunday.")
    back!()
    # Its next snapshot has the card no more.
    Store.update("annex", &put_in(&1.snapshot["waiting"], []))
    assert {:snooze, _} = run!()

    {:ok, view, _html} = live(conn, "/")
    card = "#object-" <> @row
    assert has_element?(view, card, "It was settled on annex before. Decided: Delete them.")
    assert has_element?(view, card, "Your answer was not sent.")
    assert has_element?(view, card <> "-said", "You chose Move them, with your note.")
    assert has_element?(view, card <> "-said", "On Sunday.")
    count = Attention.state().count
    # It counts as long as they have not seen it, also when annex is away again.
    away!()
    assert Enum.any?(Attention.state().rows, &(&1.id == @row and Attention.counts?(&1)))
    back!()

    view |> element(card <> "-seen") |> render_click()
    _ = :sys.get_state(view.pid)
    assert Attention.state().count == count - 1
    assert job() == nil
  end

  test "its own answer of a try with no reply reads as sent" do
    annex!([item()], [:timeout, {200, %{"outcome" => "already"}}], settled("Move them"))
    answer!("Move them")
    assert :ok = run!()
    assert row() == nil
    assert Remote.answered() == []
  end

  test "a card that changed opens again with the reason and the note", %{conn: conn} do
    annex!([item()], [{409, %{"error" => Remote.changed_words()}}])
    away!()
    answer!("Move them", "On Sunday.")
    back!()
    changed = item("decision_ask", %{@decision | "question" => "Delete all of them?"})
    Store.update("annex", &put_in(&1.snapshot["waiting"], [changed]))
    assert {:snooze, _} = run!()
    digest = item()["digest"]
    assert_received {:posted, @path, %{"digest" => ^digest}}

    {:ok, view, _html} = live(conn, "/")
    assert has_element?(view, @card, "Delete all of them?")
    assert has_element?(view, @card, "The question changed. Your answer was not sent.")
    assert has_element?(view, @card <> "-opt-0:not([disabled])")
    assert row().data.hold.answer["note"] == "On Sunday."
    assert Attention.counts?(row())

    # A new answer ends it.
    view |> element(@card <> "-opt-1") |> render_click()
    render_async(view)
    assert_received {:posted, @path, %{"choice" => "Delete them"}}
    assert job() == nil
  end

  test "an update of annex that sends the same question otherwise does not stop the answer" do
    annex!([item()])
    away!()
    answer!("Move them")
    back!()
    same = item("decision_ask", @decision, %{"more" => true})
    Store.update("annex", &put_in(&1.snapshot["waiting"], [same]))
    assert :ok = run!()
    digest = same["digest"]
    assert_received {:posted, @path, %{"digest" => ^digest}}
  end

  test "a question is kept too, and one that asks for a secret never is" do
    annex!([item("question", @question)])
    away!()
    row = row("peer-annex--question-h-32")
    opts = [decision: "answer", answers: %{"color" => ["Red"]}]
    assert {:ok, {:waits, %{"choice" => "Red"}}} = KeptAnswers.answer(row, opts)
    back!()
    assert :ok = run!()
    assert_received {:posted, _, %{"decision" => "answer", "answers" => %{"color" => ["Red"]}}}

    hidden = put_in(@question, ["questions", Access.at(0), "secret"], true)
    Store.update("annex", &put_in(&1.snapshot["waiting"], [item("question", hidden)]))
    away!()
    row = row("peer-annex--question-h-32")
    refute KeptAnswers.keeps?(row)
  end

  test "what runs or signs something off is never kept" do
    annex!([item() | FleetStub.snapshot()["waiting"]])
    away!()

    for %{kind: kind} = row <- Remote.rows(), kind != :decision_ask do
      refute KeptAnswers.keeps?(row), "#{kind} is kept"
    end

    refute KeptAnswers.keeps?(row(), decision: "decide", choice: "Update first")
    refute KeptAnswers.keeps?(row(), decision: "dismiss")
  end
end
