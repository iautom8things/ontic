defmodule Ontic.Holds.QuestionsTest do
  # Question holds: an agent's question to the owner through Gate.question/2,
  # answered or dismissed through Ontic.Holds, never answered by a path
  # that allows a call, and withdrawn with its turn.
  use Ontic.RuntimeCase, async: true

  @moduletag :holds

  alias Ontic.{FakeHarness, Holds, Pending, Repo, Runtime}
  alias Ontic.Holds.Hold
  alias Ontic.Runtime.{Asks, Gate}

  @questions [
    %{
      "id" => "Which color?",
      "header" => "Color",
      "question" => "Which color?",
      "options" => [%{"label" => "Red", "description" => nil}, %{"label" => "Blue"}],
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

  defp ask!(id, message \\ "m-1") do
    say!(id, message, "!approval AskUserQuestion")

    %{event: {:approval_requested, %{request_id: request}}} =
      await_event(id, {:approval_requested, _})

    call = %{
      request_id: request,
      tool: "AskUserQuestion",
      tool_use_id: "toolu_q",
      kind: :question,
      questions: @questions
    }

    {:ask, hold} = Gate.question(call, %{session_id: id})
    hold
  end

  defp items(hold),
    do: Repo.all(from i in Pending.Item, where: fragment("?->>'hold_id' = ?", i.refs, ^hold.id))

  @tag spec: "ontic.ontology.req.runtime_impact"
  test "a prohibited session cannot receive an answer", %{seeded: s, log: log} do
    id = start!(s.pm)
    hold = ask!(id)
    session = Repo.get!(Ontic.Sessions.Session, id)
    rule = "deny profile #{session.harness}/#{session.profile}"
    {:ok, _} = Ontic.Ontology.capture_agreement(:owner, s.triage, "No access", rule, %{})
    answers = %{"Which color?" => ["Blue"], "token" => ["private"]}
    assert {:error, {:refused, _}} = Holds.answer_question(:owner, hold, answers)
    assert Repo.get!(Hold, hold.id).status == :pending
    assert FakeHarness.entries(log, "approval") == []
  end

  @tag spec: "ontic.web.threads.req.question_card"
  test "questions strip secret answers, reject approve/incomplete answers, and handle dismiss and turn/session settlement",
       %{seeded: s, log: log} do
    id = start!(s.pm)
    hold = ask!(id, "m-1")

    assert %Hold{kind: :question, status: :pending, tool: "AskUserQuestion"} = hold
    assert hold.payload["request_id"] == "req-1"
    assert Holds.questions(hold) == @questions
    assert [%{offers: ~w(answer dismiss)}] = items(hold)

    assert {:error, :not_offered} = Holds.approve(:owner, hold)

    assert {:error, :unanswered} =
             Holds.answer_question(:owner, hold, %{"Which color?" => ["Red"], "token" => [" "]})

    assert FakeHarness.entries(log, "approval") == []

    answers = %{"Which color?" => ["Blue"], "token" => ["s3cr3t"]}

    assert {:ok, %Hold{status: :approved} = answered} =
             Holds.answer_question(:owner, hold, answers)

    # The fake writes its log by itself, so the turn ends before the log is read.
    await_event(id, {:turn_done, _})
    assert [%{"answers" => ^answers}] = FakeHarness.entries(log, "approval")
    assert answered.payload["answers"] == %{"Which color?" => ["Blue"]}
    refute inspect(Repo.get!(Hold, hold.id)) =~ "s3cr3t"
    assert [%{status: :settled}] = items(hold)

    dismissed_hold = ask!(id, "m-2")

    assert {:ok, %Hold{status: :denied, result: "Dismissed."}} =
             Holds.dismiss_question(:owner, dismissed_hold)

    await_event(id, {:turn_done, _})
    assert List.last(FakeHarness.entries(log, "approval"))["value"] == "deny"

    turn_hold = ask!(id, "m-3")
    :ok = Runtime.stop_turn(id)
    assert eventually(fn -> Holds.get(turn_hold.id).status == :withdrawn end)
    assert %Hold{status: :withdrawn, result: receipt} = Holds.get(turn_hold.id)
    assert receipt == Holds.turn_receipt()

    open = ask!(id, "m-4")
    assert [%Hold{id: settled}] = Asks.settle([id])
    assert settled == open.id
  end
end
