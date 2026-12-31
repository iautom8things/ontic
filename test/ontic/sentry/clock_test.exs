defmodule Ontic.Sentry.ClockTest do
  # What a watch does when a time of it has come (ontic.sentry.clock).
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :tools
  @moduletag spec: "ontic.sentry.clock"

  import Ontic.SentryRows

  alias Ontic.Jobs.{SentryClock, SentryStart, SentryTicket}
  alias Ontic.{Sentry, SharedBoards}
  alias Ontic.Sentry.{Clock, Incident, Question}

  setup do
    SharedBoards.start!(["/tmp/checkout-board"])
    test = self()

    Req.Test.stub(Ontic.Req, fn conn ->
      send(test, :github)
      Req.Test.json(conn, %{data: %{repository: %{open: %{nodes: []}, merged: %{nodes: []}}}})
    end)

    :ok
  end

  defp active(more \\ %{}), do: link!(Map.merge(%{status: :active, board: "chk"}, more))
  defp run(link, minutes), do: Clock.run(link.id, 1, at(minutes))
  defp again(%schema{id: id}), do: Repo.get!(schema, id)
  defp rows(link), do: Repo.all(from i in Incident, where: i.link_id == ^link.id, order_by: i.n)

  defp questions(link),
    do: Repo.all(from q in Question, where: q.link_id == ^link.id, order_by: q.remind_at)

  defp asked(question), do: Enum.map(question.incidents, & &1["n"])

  test "fifteen incidents make one question of twelve, and the rest wait for the next" do
    link = active()
    for n <- 1..14, do: incident!(link, n, %{count: 100 - n})
    incident!(link, 15, %{level: "fatal"})

    run(link, 0)
    assert [question] = questions(link)
    assert asked(question) == [15 | Enum.to_list(1..11)]
    assert question.about["more"] == 3
    assert {question.remind_at, question.ticket_at} == {at(240), at(360)}
    assert_received :github
    refute_received :github

    run(link, 29)
    assert [_one] = questions(link)
    run(link, 30)
    assert [_one, next] = questions(link)
    assert asked(next) == [12, 13, 14]
  end

  test "an urgent one does not wait for the others, nor they for it" do
    link = active(%{next_ask_at: at(20)})
    incident!(link, 1)
    incident!(link, 2, %{urgent: true})
    run(link, 0)
    assert [%{about: %{"urgent" => true}} = question] = questions(link)
    assert {asked(question), question.remind_at, question.ticket_at} == {[2], at(60), at(120)}
    assert Clock.next(link) == at(20)

    incident!(link, 3, %{urgent: true})
    run(link, 9)
    assert [_one] = questions(link)
    run(link, 10)
    assert [_one, _two] = questions(link)
  end

  test "an incident with a worker is not asked about" do
    link = active()
    incident!(link, 1)
    incident!(link, 2)

    facts = %{
      "missing" => [],
      "pulls" => [],
      "tickets" => [%{"id" => "chk-w", "status" => "open", "issues" => ["551"]}],
      "workers" => [%{"ref" => "chk-w", "ticket" => "chk-w", "pull" => nil, "machine" => nil}],
      "release" => nil
    }

    Repo.update!(Ecto.Changeset.change(link, facts: facts, facts_at: at(0)))
    run(link, 0)
    assert [%{state: :being_fixed, worker_ref: "chk-w"}, %{state: :asked}] = rows(link)
    assert [%{about: %{"busy" => [%{"n" => 1}]}} = question] = questions(link)
    assert asked(question) == [2]
  end

  test "no answer brings one reminder and then a ticket, which the shadow only counts" do
    link = link!()
    incident!(link, 1)
    for minutes <- [0, 239, 240, 359, 360, 900], do: run(link, minutes)

    assert [%{state: :asked, asked_count: 3, ticket_want: :open} = row] = rows(link)
    assert {row.ticket_id, row.ticket_key, row.ticket_gen, row.due_at} == {nil, nil, 0, nil}
    assert Enum.all?(row.log, &(&1["actor"] == "shadow"))
    assert [%{void_reason: "shadow", void_at: void, sent_at: nil}] = questions(link)
    assert void == at(0)

    day = %{"questions" => 1, "reminders" => 1, "tickets" => 1}
    assert again(link).days == %{"2026-12-30" => day}
    assert Sentry.tally(again(link), at(900)) =~ "A day: 1.0 questions, 1.0 tickets, 0.0 issues"
  end

  @tag spec: "ontic.sentry.worker"
  test "no answer to the question and its reminder brings a ticket and never a worker" do
    link = active()
    row = incident!(link, 1)
    for minutes <- [0, 240, 360, 720], do: run(link, minutes)

    assert %{state: :asked, asked_count: 3, start_id: nil, ticket_want: :open} = again(row)
    assert [_ticket] = all_enqueued(worker: SentryTicket)
    assert all_enqueued(worker: SentryStart) == []
  end

  test "after a sleep every deadline that passed gets an hour" do
    link = active()
    for n <- 1..3, do: incident!(link, n)
    run(link, 0)
    run(link, 600)
    assert Enum.map(rows(link), &{&1.asked_count, &1.due_at}) == List.duplicate({1, at(660)}, 3)
    run(link, 659)
    assert Enum.all?(rows(link), &(&1.asked_count == 1))
    run(link, 660)
    assert Enum.all?(rows(link), &(&1.asked_count == 2))
  end

  test "a machine that is not the Home does nothing" do
    link = active(%{home_machine: "pine"})
    incident!(link, 1)
    run(link, 0)
    assert questions(link) == []
    refute_received :github
  end

  describe "the end of the shadow" do
    test "forty incidents are asked about anew, at most five questions on the first day" do
      link = link!()
      for n <- 1..70, do: incident!(link, n, %{last_seen: at(60 * 60)})
      for n <- 71..80, do: incident!(link, n)
      for minutes <- 0..(60 * 72)//30, do: run(link, minutes)
      assert Enum.all?(rows(link), &(&1.ticket_want == :open))
      shadow = length(questions(link))

      start = 60 * 72
      Ontic.TestEnv.put(Sentry, sends: true)
      assert {:ok, :active} = Sentry.activate(link.id, 1, at(start))
      {recent, old} = link |> rows() |> Enum.split(70)
      assert Enum.all?(recent, &(&1.state == :new and &1.asked_count == 0 and &1.ask_id == nil))
      assert Enum.all?(old, &(&1.state == :closed and &1.closed_reason == :shadow))
      assert Enum.all?(recent ++ old, &(&1.ticket_want == nil))
      refute Enum.any?(recent ++ old, &(inspect(&1.log) =~ "shadow"))
      assert [_job] = all_enqueued(worker: SentryClock)

      sent = fn -> length(questions(link)) - shadow end
      run(link, start)
      assert sent.() == 1
      for minutes <- 30..(60 * 24 - 30)//30, do: run(link, start + minutes)
      assert sent.() == 5
      run(link, start + 60 * 24)
      assert sent.() == 6
      assert Enum.count(questions(link), &(&1.void_at == nil)) == 6
    end

    @tag spec: "ontic.sentry.active"
    test "it ends after three days, once, at the Home and with a part that sends" do
      Ontic.TestEnv.put(Sentry, sends: false)
      link = link!(%{shadow_at: at(60)})
      day = 24 * 60
      assert {:ok, {:error, "It tries out until" <> _}} = Sentry.activate(link.id, 1, at(3 * day))
      later = at(3 * day + 60)
      assert {:ok, {:error, "Ontic can't send" <> _}} = Sentry.activate(link.id, 1, later)
      assert again(link).status == :shadow

      Ontic.TestEnv.put(Sentry, sends: true)
      assert :ok = Sentry.can_activate(link, later)

      assert {:error, "pine watches" <> _} =
               Sentry.can_activate(%{link | home_machine: "pine"}, later)

      assert {:error, "This watch does not" <> _} =
               Sentry.can_activate(%{link | status: :paused}, later)

      assert {:error, :not_home} = Sentry.activate(link.id, 2, later)
      assert {:ok, :active} = Sentry.activate(link.id, 1, later)
      assert {:ok, {:error, "This watch asks" <> _}} = Sentry.activate(link.id, 1, later)
      assert again(link).active_at == later
    end
  end

  describe "the job" do
    test "a link has one, at its next time, and the sweep makes a lost one again" do
      link = active()
      assert :ok = SentryClock.reconcile()
      assert all_enqueued(worker: SentryClock) == []

      later = DateTime.add(DateTime.utc_now(), 3600)
      row = incident!(link, 1, %{due_at: later})
      SentryClock.reconcile()
      SentryClock.reconcile()
      assert [%{scheduled_at: ^later}] = all_enqueued(worker: SentryClock)

      sooner = DateTime.add(later, -1800)
      Repo.update!(Ecto.Changeset.change(row, due_at: sooner))
      SentryClock.set!(link)
      assert [%{scheduled_at: ^sooner}] = all_enqueued(worker: SentryClock)
    end

    test "it asks, and comes back for the reminder" do
      link = active()
      incident!(link, 1, %{due_at: DateTime.utc_now()})
      assert :ok = perform_job(SentryClock, %{link_id: link.id, home_gen: 1})
      assert [%{state: :asked, due_at: due}] = rows(link)
      assert [%{scheduled_at: ^due}] = all_enqueued(worker: SentryClock)
    end
  end
end
