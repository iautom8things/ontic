defmodule Ontic.Holds.OwnWordsTest do
  # What the owner writes on a card goes with the choice, or is the answer.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :holds
  @moduletag spec: "ontic.attention.own_words"

  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2]

  alias Ontic.{Attachments, Holds}
  alias Ontic.Holds.{Notify, Words}
  alias OnticWeb.ObjectComponents

  setup do
    session = session!(seed!().pm, %{status: :waiting})
    row = %{agent_id: session.agent_id, session_id: session.id, project_id: nil, turn: 1}

    ask = %{
      topic: "The panel",
      question: "Which version goes in?",
      options: [%{"label" => "A"}, %{"label" => "B"}]
    }

    {:ok, hold} = Holds.open_decision_ask(row, ask)
    %{hold: hold, session: session}
  end

  defp send!(hold),
    do: Holds.send_answer(hold.id, DateTime.add(DateTime.utc_now(), 60))

  defp told, do: for(%{args: %{"text" => text}} <- all_enqueued(worker: Notify), do: text)

  test "with no choice their words are the answer, for the agent and for the decision", c do
    words = "A, but with the menu of B."
    assert {:ok, kept} = Holds.answer_decision(c.hold.id, "", words)
    assert kept.answer == %{"choice" => words, "own" => true}
    assert ObjectComponents.chose(kept.answer) == "You answered: #{words}"

    # Undo gives the words back to the field.
    assert {:ok, open} = Holds.take_back_answer(:owner, c.hold.id)
    assert Words.typed(open.answer) == words

    {:ok, _} = Holds.answer_decision(c.hold.id, nil, words)
    assert {:ok, %{hold: sent, fact: fact}} = send!(c.hold)
    assert fact.value_text == "Which version goes in? #{words}"
    assert sent.result =~ words
    assert [text] = told()
    assert text =~ "in their own words, none of your options: #{words}"
    assert text =~ "This closed the card."
    assert text =~ "open a new card with `decisions_ask`"
    assert {:error, :empty_choice} = Holds.answer_decision(hold!(c).id, " ", " ")
  end

  test "a note stands with the choice, and one that comes after it still goes along", c do
    {:ok, kept} = Holds.answer_decision(c.hold.id, "A", "Only on the desk.")
    assert ObjectComponents.chose(kept.answer) == "You chose A, with your note."
    {:ok, later} = Holds.add_words(:owner, c.hold.id, "Only on the desk, for now.")
    assert later.answer["choice"] == "A"
    # It waits while they type.
    assert DateTime.diff(later.answer_at, kept.answer_at) > 15

    # Words they took out again do not go, and once they are done only Undo's seconds are left.
    {:ok, none} = Holds.add_words(:owner, c.hold.id, "")
    refute none.answer["note"]
    {:ok, done} = Holds.add_words(:owner, c.hold.id, "Only on the desk, for now.", done?: true)
    assert DateTime.diff(done.answer_at, DateTime.utc_now()) <= 6

    assert {:ok, %{hold: sent, fact: fact}} = send!(c.hold)
    assert fact.value_text == "Which version goes in? A. Only on the desk, for now."
    assert sent.result =~ "Decided: A. Note: Only on the desk, for now ("
    assert [text] = told()
    assert text =~ "A. Note: Only on the desk, for now."
    refute text =~ "This closed the card."

    # After the answer went out the agent gets the words on their own.
    assert {:error, :decided} = Holds.add_words(:owner, hold!(c).id, "Too early")
    # Each pause saves the whole field, and they are one message, without what went already.
    first = "Only on the desk, for now."
    {:ok, _hold} = Holds.add_words(:owner, c.hold.id, first)
    {:ok, _hold} = Holds.add_words(:owner, c.hold.id, first <> " And no")
    {:ok, _hold} = Holds.add_words(:owner, c.hold.id, first <> " And no icon.")
    assert [note, _answer] = Enum.sort_by(told(), &String.contains?(&1, "answered by"))
    assert String.ends_with?(note, "(\"The panel\"): And no icon.")
  end

  test "what they attach reaches the agent by its path and stays out of the decision", c do
    path = Path.join(Ontic.TestTmp.dir!("own-words"), "sketch.txt")
    File.write!(path, "a sketch")
    {:ok, ref} = Attachments.receive_file(Attachments.scope(c.session), path, "sketch.txt")
    note = "Like this.\n\n" <> Words.attached_line(ref.name, ref.id)

    {:ok, _kept} = Holds.answer_decision(c.hold.id, "", note)
    assert {:ok, %{fact: fact}} = send!(c.hold)
    assert fact.value_text == "Which version goes in? Like this."
    assert [text] = told()
    assert text =~ "Attached: sketch.txt, at `#{ref.path}`"

    # A file with no words is an answer too.
    {:ok, only} = Holds.answer_decision(hold!(c).id, "", Words.attached_line(ref.name, ref.id))
    assert only.answer["own"]
  end

  test "words answer the questions that have no answer, but never a secret one", c do
    questions = [
      %{"id" => "color", "question" => "Which color?", "options" => [%{"label" => "Red"}]},
      %{"id" => "token", "question" => "The token?", "options" => [], "secret" => true}
    ]

    hold = %{c.hold | kind: :question, payload: %{"questions" => questions}}
    answers = &ObjectComponents.question_answers(hold, &1, "A dark one")

    assert answers.(%{}) == %{"color" => ["A dark one"], "token" => []}

    assert answers.(%{"0" => %{"pick" => "Red"}, "1" => %{"password" => "x"}}) ==
             %{"color" => ["Red", "Note: A dark one"], "token" => ["x"]}
  end

  defp hold!(c) do
    row = %{agent_id: c.session.agent_id, session_id: c.session.id, project_id: nil, turn: 2}
    ask = %{topic: "Another", question: "And now?", options: [%{"label" => "Yes"}]}
    {:ok, hold} = Holds.open_decision_ask(row, ask)
    hold
  end
end
