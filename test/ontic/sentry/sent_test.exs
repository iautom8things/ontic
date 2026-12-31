defmodule Ontic.Sentry.SentTest do
  # The question on its way to the PM's own conversation (ontic.sentry.sent), with a real session.
  use Ontic.RuntimeCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :runtime
  @moduletag spec: "ontic.sentry.sent"

  import Ontic.SentryRows

  alias Ontic.{FakeHarness, Projects, Repo, SharedBoards, Watches}
  alias Ontic.Jobs.SentryAsk
  alias Ontic.Projects.Lead
  alias Ontic.Runtime.Records
  alias Ontic.Sentry.{Answers, Clock, Question}
  alias Ontic.Sessions.{Session, Turn}

  setup do
    SharedBoards.start!(["/tmp/checkout-board"])
    Ontic.TestEnv.put(Watches, ready: true)

    Req.Test.stub(Ontic.Req, fn conn ->
      Req.Test.json(conn, %{data: %{repository: %{open: %{nodes: []}, merged: %{nodes: []}}}})
    end)

    link = link!(%{status: :active})
    {:ok, agent} = Lead.ensure(:owner, Projects.get(link.project_id, as: :owner))
    id = start!(agent, [])
    incident!(link, 1)
    :ok = Clock.run(link.id, 1, at(0))
    {:ok, link: link, id: id, question: Repo.one!(Question)}
  end

  defp said(log), do: for(p <- FakeHarness.prompts(log), do: p["text"])

  defp ended!(id, seq) do
    assert eventually(fn ->
             match?(%Turn{ended_at: %DateTime{}, seq: s} when s >= seq, Records.last_turn(id))
           end)
  end

  defp job(what), do: Enum.find(all_enqueued(worker: SentryAsk), &(&1.args["what"] == what))
  defp run(what), do: perform_job(SentryAsk, job(what).args)

  test "it wakes the PM once, and a turn that ends without an answer gets one line", c do
    assert :ok = run("ask")
    ended!(c.id, 1)
    assert :ok = run("ask")
    assert [text] = said(c.log)
    assert text =~ "[Ontic: Sentry triage of checkout-api. Written by code, not by a person.]"
    assert text =~ "Answer all in one call of triage_answer."
    assert text =~ "CHECKOUT-31"
    assert %Turn{via: "triage"} = Records.last_turn(c.id)
    assert Repo.reload!(c.question).sent_at

    assert :ok = run("hint")
    ended!(c.id, 2)
    assert [_question, line] = said(c.log)
    assert line =~ "To record that, call triage_answer with question #{c.question.code}."

    # That line was the reminder.
    :ok = Clock.run(c.link.id, 1, at(240))
    assert job("again") == nil
    assert Repo.get!(Session, c.id)
  end

  test "the reminder goes out once, and nothing after an answer", c do
    assert :ok = run("ask")
    ended!(c.id, 1)
    :ok = Clock.run(c.link.id, 1, at(240))
    assert :ok = run("again")
    ended!(c.id, 2)
    assert [_question, again] = said(c.log)
    assert again =~ "has no answer yet"
    assert again =~ "This is the only reminder."

    pm = Repo.get!(Session, c.id)
    noise = [%{"incident" => "CHECKOUT-31", "answer" => "noise"}]
    assert {:ok, _} = Answers.take({:pm, pm}, c.question.code, noise, at(250))
    assert :ok = run("hint")
    assert length(said(c.log)) == 2
  end

  test "a question that was taken back is not sent", c do
    Repo.update!(Ecto.Changeset.change(c.question, void_at: at(1), void_reason: "lead_changed"))
    assert :ok = run("ask")
    assert said(c.log) == []
  end
end
