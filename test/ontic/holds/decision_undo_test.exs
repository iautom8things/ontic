defmodule Ontic.Holds.DecisionUndoTest do
  # An answer to a decision waits 6 seconds before it goes out, and can be taken back.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :holds
  @moduletag spec: "ontic.attention.decision_undo"

  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2]

  alias Ontic.{Attention, Holds, Ledger, Pending, Repo}
  alias Ontic.Agents.Presence
  alias Ontic.Holds.{Hold, Notify}
  alias Ontic.Jobs.DecisionAnswer
  alias Ontic.Ontology.{DecisionAsk, Fact}
  alias Ontic.Runtime.Asks
  alias OnticWeb.Components.ThreadTrustComponents

  setup do
    session = session!(seed!().pm, %{status: :waiting})
    row = %{agent_id: session.agent_id, session_id: session.id, project_id: nil, turn: 1}

    ask = %{
      topic: "Rounding",
      question: "Now?",
      options: [%{"label" => "Yes"}, %{"label" => "No"}]
    }

    {:ok, hold} = Holds.open_decision_ask(row, ask)
    {:ok, hold: hold, key: Presence.key(session), session: session}
  end

  defp later, do: DateTime.add(DateTime.utc_now(), 7)

  defp listed do
    state = Attention.state(cards: [], agents: false, fleet: false)
    refs = fn rows -> for %{data: %{hold: %{ref: ref}}} <- rows, do: ref end
    {refs.(state.rows), refs.(state.answered), state.count}
  end

  defp facts, do: Repo.aggregate(Fact, :count)

  test "an answer leaves the count at the tap and goes out once, when its time is over", c do
    %{hold: %{id: id, ref: ref} = hold} = c
    {_rows, [], before} = listed()

    assert {:ok, answered} = Holds.answer_decision(id, " Yes ", " Keep the cents ")
    assert Hold.answered?(answered)
    assert answered.answer == %{"choice" => "Yes", "note" => "Keep the cents"}
    assert {rows, [^ref], count} = listed()
    assert ref not in rows and count == before - 1
    assert Presence.waiting(c.key) == 0

    # Nothing is out yet, whoever asks.
    assert Holds.get(id).status == :pending
    assert Pending.open_for(:hold, "hold_id", id) != []
    refute_enqueued(worker: Notify)
    known = facts()
    assert {:error, :early} = Holds.send_answer(id)
    assert {:snooze, 1} = perform_job(DecisionAnswer, %{hold_id: id})

    assert_enqueued(
      worker: DecisionAnswer,
      args: %{hold_id: id},
      scheduled_at: answered.answer_at
    )

    assert {:ok, %{hold: sent, fact: fact}} = Holds.send_answer(id, later())
    assert sent.status == :approved and sent.result =~ "Yes"
    assert {sent.answer, sent.answer_at} == {nil, nil}
    assert fact.qualifiers["note"] == "Keep the cents"
    assert Pending.open_for(:hold, "hold_id", id) == []

    assert [%{args: %{"message_id" => "decision-answer:" <> ^id, "text" => text}}] =
             all_enqueued(worker: Notify)

    assert text =~ "Yes" and text =~ "Keep the cents" and text =~ fact.ref

    # A second job finds nothing to send.
    assert {:error, :decided} = Holds.send_answer(id, later())
    assert :ok = perform_job(DecisionAnswer, %{hold_id: id})
    assert [_one] = all_enqueued(worker: Notify)
    assert facts() == known + 1
    assert {:error, :decided} = Holds.take_back_answer(:owner, hold)
  end

  test "an answer that was taken back is nowhere the agent reads", %{hold: %{id: id, ref: ref}} do
    known = facts()
    {:ok, _} = Holds.answer_decision(id, "Yes", "Quillfeather only")
    assert {:ok, back} = Holds.take_back_answer(:owner, ref)

    # The note stays for the next try.
    assert Hold.asking?(back) and back.answer == %{"note" => "Quillfeather only"}
    assert {[^ref], [], _count} = listed()

    # The job it had comes and does nothing, and a second Undo changes nothing.
    assert :ok = perform_job(DecisionAnswer, %{hold_id: id})
    assert {:ok, ^back} = Holds.take_back_answer(:owner, id)
    refute_enqueued(worker: Notify)
    assert facts() == known

    history = Repo.all(from r in "change_rows", where: r.row_id == ^id, select: r.old)
    assert length(history) > 2
    refute inspect(history) =~ "Quillfeather"
    refute inspect(Repo.all(from c in Ledger.Change, select: c.reason)) =~ "Quillfeather"

    # The next answer has its own six seconds.
    assert {:ok, again} = Holds.answer_decision(id, "No")
    assert DateTime.after?(again.answer_at, DateTime.utc_now())
    assert {:ok, %{hold: %{result: "Decided: No" <> _}}} = Holds.send_answer(id, later())
  end

  test "a restart neither loses an answer nor sends it early", %{hold: %{id: id}} do
    {:ok, _} = Holds.answer_decision(id, "Yes")
    Repo.delete_all(Oban.Job)

    assert DecisionAnswer.reconcile_boot() == []
    assert DecisionAnswer.reconcile_boot(now: later()) == [id]
    assert_enqueued(worker: DecisionAnswer, args: %{hold_id: id})
    assert {:ok, _sent} = Holds.send_answer(id, later())
    assert DecisionAnswer.reconcile_boot(now: later()) == []
  end

  test "the first tap counts, and nothing else settles it meanwhile", %{hold: hold} = c do
    assert {:error, :owner_only} =
             Holds.answer_decision(hold.id, "Yes", nil, actor: {:agent, "x"})

    assert {:error, :empty_choice} = Holds.answer_decision(hold.id, " ")
    assert {:ok, _} = Holds.answer_decision(hold.id, "Yes", nil, actor: {:owner, "peer:annex"})

    until = DateTime.add(DateTime.utc_now(), 1800)
    assert {:error, :decided} = Holds.answer_decision(hold.id, "No")
    assert {:error, :decided} = Holds.deny(:owner, hold.id)
    assert {:error, :decided} = Holds.snooze(:owner, [hold.ref], until)

    assert Asks.withdraw_superseded_ship_holds(
             serving_sha: "abc1234",
             ancestor_fn: fn _, _, _ -> true end
           ) == []

    ctx = Ontic.Tools.Context.for_session(c.session)

    assert {:error, words} =
             Ontic.Tools.Decisions.call("decisions.withdraw", %{"hold" => hold.ref}, ctx)

    refute words =~ "answer"

    assert {:ok, %{hold: %{result: "Decided: Yes" <> _}}} = Holds.send_answer(hold.id, later())
  end

  test "words that cannot be recorded are refused at the tap", %{hold: hold} do
    assert DecisionAsk.check(hold, "Yes", nil) == :ok
    assert DecisionAsk.check(hold, "", nil) == {:error, :empty_choice}
    assert {:error, :owner_only} = Holds.take_back_answer({:agent, "x"}, hold)
  end

  test "the option the agent recommends stands out, and without one all are alike" do
    options = for label <- ["Yes", "Yes, later", "No"], do: %{label: label}

    drawn =
      &for(
        %{label: label} <- options,
        do: ThreadTrustComponents.option_intent(options, &1, label)
      )

    assert drawn.(nil) == [:secondary, :secondary, :secondary]
    assert drawn.("Whatever suits you") == [:secondary, :secondary, :secondary]
    assert drawn.("Yes, later. It is safer.") == [:tertiary, :secondary, :tertiary]
    assert drawn.("yes - it is cheap") == [:secondary, :tertiary, :tertiary]
    assert drawn.("I would say No here") == [:tertiary, :tertiary, :secondary]
  end

  test "an answer ends a snooze", %{hold: hold} do
    {:ok, 1} = Holds.snooze(:owner, [hold.ref], DateTime.add(DateTime.utc_now(), 1800))
    {:ok, _} = Holds.answer_decision(hold.id, "Yes")
    assert {:ok, back} = Holds.take_back_answer(:owner, hold.id)
    assert Hold.asking?(back)
  end
end
