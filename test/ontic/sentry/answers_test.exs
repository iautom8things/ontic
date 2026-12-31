defmodule Ontic.Sentry.AnswersTest do
  # The answer to a question about Sentry issues (ontic.sentry.answered), and who it is asked of
  # (ontic.sentry.assigned). This machine is harbor.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :tools
  @moduletag spec: "ontic.sentry.answered"

  import Ontic.SentryRows
  import Ontic.ToolsHelpers, only: [clean_secrets: 1, ctx: 1, session!: 1, session!: 2]

  alias Ontic.{Bw, Projects, SharedBoards, Threads, Tools}
  alias Ontic.Jobs.{SentryAsk, SentryClock}
  alias Ontic.Projects.{Lead, LeadPin}
  alias Ontic.Sentry.{Answers, Clock, Facts, Incident, Link, Question}

  @board "/tmp/checkout-board"
  @actor {:system, :sentry}

  setup :clean_secrets

  setup do
    SharedBoards.start!([@board])

    Req.Test.stub(Ontic.Req, fn conn ->
      Req.Test.json(conn, %{data: %{repository: %{open: %{nodes: []}, merged: %{nodes: []}}}})
    end)

    link = link!(%{status: :active})
    {:ok, agent} = Lead.ensure(:owner, project(link))
    {:ok, link: link, agent: agent, pm: session!(agent)}
  end

  defp project(link), do: Projects.get(link.project_id, as: :owner)
  defp again(%schema{id: id}), do: Repo.get!(schema, id)

  defp row(link, n), do: Repo.get_by!(Incident, link_id: link.id, n: n)

  # A question about `count` incidents, CHECKOUT-31 and on.
  defp ask!(link, count) do
    for n <- 1..count, do: incident!(link, n, %{count: 100 - n})
    :ok = Clock.run(link.id, 1, at(0))
    question(link)
  end

  defp question(link) do
    Repo.one!(
      from q in Question,
        where: q.link_id == ^link.id and is_nil(q.consumed_at) and is_nil(q.void_at)
    )
  end

  defp one(n, answer, more \\ %{}),
    do: Map.merge(%{"incident" => "CHECKOUT-3#{n}", "answer" => answer}, more)

  defp take(c, code, answers), do: Answers.take({:pm, c.pm}, code, answers, at(5))

  test "each answer does what it says, and the rest stands in a new question", c do
    q = ask!(c.link, 5)

    assert {:ok, %{"lines" => lines, "left" => ["CHECKOUT-35"], "next" => next}} =
             take(c, q.code, [
               one(1, "have_it", %{"pr" => 1160}),
               one(2, "start_agent", %{"note" => "Look at the empty cart."}),
               one(3, "noise"),
               one(4, "later", %{"hours" => 3})
             ])

    assert lines == [
             "CHECKOUT-31: pull request 1160 noted. Ontic files a ticket for it now.",
             "CHECKOUT-32: Ontic files a ticket. A worker starts once the ticket is on the board.",
             "CHECKOUT-33: noise for 90 days, up to 50 events an hour.",
             "CHECKOUT-34: asked again in 3 hours."
           ]

    assert %{state: :being_fixed, pr_repo: "acme/checkout", pr_number: 1160} = row(c.link, 1)
    assert %{state: :being_fixed, start_id: "" <> _, ticket_want: :open} = row(c.link, 2)
    assert %{state: :known_noise} = row(c.link, 3)
    assert [%{"issue" => "553"}] = again(c.link).noise
    assert row(c.link, 4).snoozed_until == at(185)

    rest = question(c.link)
    assert {rest.code, rest.ticket_at, rest.remind_at} == {next, q.ticket_at, q.remind_at}
    assert Enum.map(rest.incidents, & &1["n"]) == [5]
    assert %{state: :asked, asked_count: 1} = left = row(c.link, 5)
    assert left.ask_id == rest.id
    # Nobody is written to for the rest before the reminder.
    assert [%{args: %{"ask_id" => sent}}] = all_enqueued(worker: SentryAsk)
    assert sent == q.id
  end

  test "a question is used once: the same answer again gets the same reply", c do
    q = ask!(c.link, 1)
    answers = [one(1, "start_agent")]
    assert {:ok, outcome} = take(c, q.code, answers)
    before = row(c.link, 1)
    assert {:ok, ^outcome} = take(c, q.code, answers)

    assert {:ok, %{"lines" => ["This question was answered already." | same]}} =
             take(c, q.code, [one(1, "noise")])

    assert same == outcome["lines"]
    assert row(c.link, 1) == before
  end

  test "a wrong entry is named, and an answer of only wrong ones uses nothing up", c do
    q = ask!(c.link, 3)

    for {entry, why} <- [
          {one(1, "have_it", %{"hours" => 3}), "have_it takes no \"hours\"."},
          {one(1, "later"), "later needs hours or next_release"},
          {one(1, "later", %{"hours" => 337}), "hours must be a whole number from 1 to 336."},
          {one(1, "later", %{"next_release" => true}), "Sentry names no release"},
          {one(1, "noise", %{"note" => String.duplicate("a", 501)}), "note is longer"},
          {one(1, "fixed"), "answer must be one of"},
          {one(9, "noise"), "it is not in this question."},
          {one(1, "have_it", %{"ticket" => "chk-99"}), "chk-99 is not on this project's board."},
          {%{"incident" => 14, "answer" => "noise"}, "each entry needs incident and answer."}
        ] do
      assert {:error, text} = take(c, q.code, [entry])
      assert text =~ why
    end

    assert {:error, "There is no question" <> _} = take(c, "q-none", [one(1, "noise")])
    assert {:error, _} = take(c, q.code, "noise")
    assert again(q).consumed_at == nil

    assert {:ok, %{"left" => ["CHECKOUT-32", "CHECKOUT-33"]}} =
             take(c, q.code, [one(1, "noise"), one(2, "later"), one(3, "noise"), one(3, "noise")])
  end

  test "an issue that changed since is left alone", c do
    q = ask!(c.link, 2)
    Repo.update!(Ecto.Changeset.change(row(c.link, 1), state: :closed))

    assert {:ok, %{"lines" => [line, _noise], "left" => []}} =
             take(c, q.code, [one(1, "noise"), one(2, "noise")])

    assert line == "CHECKOUT-31: it changed meanwhile and needs no answer now."
    assert row(c.link, 1).state == :closed
  end

  test "after the next release it is asked again, once another one runs", c do
    release = &%{"version" => &1, "created_at" => &2, "last_event" => &2}
    place = %{"releases" => [release.("0.312.0", "2026-12-30T10:00:00Z")]}
    Repo.update!(Ecto.Changeset.change(c.link, place: place))
    q = ask!(c.link, 1)
    assert {:ok, _} = take(c, q.code, [one(1, "later", %{"next_release" => true})])
    assert %{snooze_release: "0.312.0", due_at: nil} = row(c.link, 1)

    state = fn obs, facts ->
      %{
        "id" => Ecto.UUID.generate(),
        "kind" => "place.state",
        "resource" => "41/production",
        "obs" => obs,
        "wish_gen" => 1,
        "facts" => Map.merge(facts, %{"newest_at" => nil, "newest_ids" => [], "since" => nil})
      }
    end

    Repo.update!(Ecto.Changeset.change(row(c.link, 1), last_seen: at(60)))
    take_state = &Ontic.Sentry.Observe.take(c.link.id, 1, [&1], at(&2))
    take_state.(state.(1, place), 70)
    assert row(c.link, 1).state == :asked
    newer = release.("0.313.0", "2026-12-30T13:00:00Z")
    take_state.(state.(2, %{"releases" => [newer | place["releases"]]}), 80)
    assert row(c.link, 1).state == :new
  end

  describe "a shared ticket" do
    test "has one owner, and a line for each issue", c do
      q = ask!(c.link, 3)

      assert {:ok, %{"lines" => [_first, second, third]}} =
               take(c, q.code, [
                 one(1, "have_it", %{"pr" => 7}),
                 one(2, "have_it", %{"same_as" => "checkout-31"}),
                 one(3, "start_agent", %{"same_as" => "CHECKOUT-31"})
               ])

      assert second == "CHECKOUT-32: noted. it shares the ticket of CHECKOUT-31."
      assert third =~ "shares the ticket of CHECKOUT-31. A worker starts"
      owner = row(c.link, 1)
      assert row(c.link, 2).same_as_id == owner.id
      assert row(c.link, 3).same_as_id == owner.id
      assert {row(c.link, 2).ticket_key, owner.ticket_want} == {nil, :open}
    end

    test "gets the line of an issue that joins it later", c do
      ticket!(c, "Fix the cart")
      q = ask!(c.link, 1)
      claim!(c.link)
      assert {:ok, _} = take(c, q.code, [one(1, "have_it", %{"ticket" => "chk-0"})])
      written!(c.link, 1)
      assert text(c) =~ "Fix the cart\n\n" <> Facts.marker(c.link, "551")

      incident!(c.link, 2, %{due_at: at(40)})
      Clock.run(c.link.id, 1, at(40))
      q = question(c.link)

      assert {:ok, %{"lines" => ["CHECKOUT-32: it shares the ticket of CHECKOUT-31."]}} =
               take(c, q.code, [one(2, "have_it", %{"ticket" => "chk-0"})])

      written!(c.link, 1)
      assert text(c) =~ Facts.marker(c.link, "551") <> "\n\n" <> Facts.marker(c.link, "552")
      assert %{same_as_id: "" <> _, ticket_id: nil} = row(c.link, 2)
    end

    test "is refused to itself, in a chain, in a cycle and without an owner", c do
      q = ask!(c.link, 4)
      same = &%{"same_as" => "CHECKOUT-3#{&1}"}

      for answers <- [
            [one(1, "have_it", same.(1))],
            [one(1, "have_it", same.(2)), one(2, "have_it", same.(1))],
            [one(1, "have_it", same.(2)), one(2, "have_it", same.(3)), one(3, "have_it")],
            [one(1, "have_it", same.(2)), one(2, "noise")],
            [one(1, "have_it", same.(2))],
            [one(1, "have_it", same.(9))],
            [one(1, "have_it"), one(2, "have_it", Map.put(same.(1), "pr", 0))]
          ] do
        assert {:error, _why} = take(c, q.code, answers)
      end

      # Another group of the same call is not touched.
      assert {:ok, %{"left" => ["CHECKOUT-31", "CHECKOUT-32", "CHECKOUT-34"]}} =
               take(c, q.code, [
                 one(1, "have_it"),
                 one(2, "have_it", same.(9)),
                 one(4, "have_it", same.(2)),
                 one(3, "noise"),
                 one(1, "noise")
               ])
    end

    test "is refused on a ticket of another watch", c do
      ticket!(c, "ontic-sentry-issue: other.example/acme/551")
      q = ask!(c.link, 1)
      assert {:error, why} = take(c, q.code, [one(1, "have_it", %{"ticket" => "chk-0"})])
      assert why =~ "belongs to another watch"
    end

    defp ticket!(_c, text),
      do: {:ok, %{"id" => "chk-0"}} = Bw.create(@actor, @board, %{title: "T", description: text})

    defp text(_c) do
      {:ok, ticket} = Bw.show(@actor, @board, "chk-0")
      ticket["description"]
    end

    defp claim!(link) do
      place = %{tenant: link.tenant, project_id: "41", slug: "checkout-api"}
      {:ok, %{ticket_id: id}} = Ontic.Sentry.Claim.take(@board, place, nil, "harbor")
      Repo.update!(Ecto.Changeset.change(link, claim_ticket_id: id))
    end

    defp written!(link, n),
      do: :ok = Ontic.Sentry.Ticket.write(row(link, n).ticket_key, DateTime.utc_now())
  end

  describe "who is asked" do
    @describetag spec: "ontic.sentry.assigned"

    test "the lead that moved away and back is another one, however it moved", c do
      {:ok, thread} =
        Threads.create(project(c.link), %{title: "Checkout"}, by: :owner)

      other = Ontic.ToolsHelpers.seed!().pm

      by_agent = fn ->
        for id <- [other.id, c.agent.id],
            do: {:ok, _} = Projects.update(:owner, project(c.link), %{lead_agent_id: id})
      end

      by_thread = fn ->
        :ok = Lead.lead_with(thread)
        {:ok, _} = Projects.update(:owner, project(c.link), %{lead_thread_id: nil})
      end

      by_pin = fn ->
        sent = %{"number" => 5, "machine" => "ridge", "at" => "2026-12-30T10:00:00Z"}
        {:ok, _} = LeadPin.learn(project(c.link), sent, "ridge")
        {:ok, _} = LeadPin.take(project(c.link))
      end

      for {moves, n} <- Enum.with_index([by_agent, by_thread, by_pin], 1) do
        incident!(c.link, n, %{due_at: at(n * 60)})
        Clock.run(c.link.id, 1, at(n * 60))
        q = question(c.link)
        assert q.to_ref["id"] == c.agent.id
        moves.()

        assert {:error, "The lead of this project changed" <> _} =
                 take(c, q.code, [one(n, "noise")])

        assert row(c.link, n).state == :asked

        # The clock asks the present lead under a new id.
        Clock.run(c.link.id, 1, at(n * 60 + 30))
        assert %{void_reason: "lead_changed"} = again(q)
        q = question(c.link)
        assert {:ok, _} = take(c, q.code, [one(n, "noise")])
      end
    end

    test "an archived lead thread leads no more, also when it comes back", c do
      {:ok, thread} =
        Threads.create(project(c.link), %{title: "Checkout"}, by: :owner)

      :ok = Lead.lead_with(thread)
      pm = session!(c.agent, %{thread_id: thread.id})
      q = ask!(c.link, 1)
      assert q.to_ref == %{"machine" => "harbor", "type" => "thread", "id" => thread.id}

      for at <- [at(1), nil],
          do: Repo.update!(Ecto.Changeset.change(Repo.reload!(thread), archived_at: at))

      assert {:error, "The lead of this" <> _} =
               Answers.take({:pm, pm}, q.code, [one(1, "noise")])
    end

    test "a new lead is asked at most twice in an episode, and then the ticket is filed", c do
      incident!(c.link, 1)
      other = Ontic.ToolsHelpers.seed!().pm

      for {id, n} <- Enum.with_index([other.id, c.agent.id, other.id]) do
        Clock.run(c.link.id, 1, at(n * 30))
        {:ok, _} = Projects.update(:owner, project(c.link), %{lead_agent_id: id})
      end

      Clock.run(c.link.id, 1, at(90))
      asked = Repo.all(from q in Question, where: q.link_id == ^c.link.id)
      assert length(asked) == 3
      assert Enum.all?(asked, &(&1.void_reason == "lead_changed"))
      for minutes <- [300, 420], do: Clock.run(c.link.id, 1, at(minutes))
      assert %{state: :asked, ticket_want: :open} = row(c.link, 1)
    end

    test "without a lead here nobody is, and the question says why until the ticket", c do
      sent = %{"number" => 5, "machine" => "ridge", "at" => "2026-12-30T10:00:00Z"}
      {:ok, _} = LeadPin.learn(project(c.link), sent, "ridge")
      q = ask!(c.link, 1)
      assert q.to_ref == %{}
      assert q.about["nobody"] =~ "The PM runs on ridge."
      assert all_enqueued(worker: SentryAsk) == []
      for minutes <- [240, 360], do: Clock.run(c.link.id, 1, at(minutes))
      assert all_enqueued(worker: SentryAsk) == []
      assert %{asked_count: 3, ticket_want: :open} = row(c.link, 1)

      # The owner can answer all the same.
      assert {:ok, _} = Answers.take({:owner, again(c.link)}, q.code, [one(1, "noise")], at(400))
      assert again(q).answer["by"] == "owner"
    end
  end

  describe "the tool" do
    @describetag spec: "ontic.tools.triage"

    defp offered?(session),
      do: "triage_answer" in for(t <- Tools.list(ctx(session)), do: t["name"])

    test "is for the conversation that leads a watched project, and no other", c do
      other = Ontic.ToolsHelpers.seed!().pm
      assert offered?(c.pm)
      refute offered?(session!(other))
      refute offered?(session!(c.agent, %{kind: :helper}))
      refute offered?(session!(c.agent, %{kind: :worker, ticket_ref: "chk-w"}))
      refute "triage_answer" in for(t <- Tools.list(ctx(c.pm).version), do: t["name"])

      tool = Enum.find(Tools.list(ctx(c.pm)), &(&1["name"] == "triage_answer"))
      refute Jason.encode!(tool) =~ "triage.answer"

      helper = ctx(session!(c.agent, %{kind: :helper}))
      assert {:error, _unknown} = Tools.call(helper, "triage.answer", %{"question" => "q-1"})

      Repo.update!(Ecto.Changeset.change(c.link, status: :paused))
      refute offered?(c.pm)
    end

    test "answers with a line for each issue and what is left", c do
      q = ask!(c.link, 2)
      args = %{"question" => q.code, "answers" => [one(1, "noise")]}

      assert {:ok, %{message: text, question: next}} =
               Tools.call(ctx(c.pm), "triage_answer", args)

      assert text =~ "CHECKOUT-31: noise for 90 days"
      assert text =~ "CHECKOUT-32 still needs a word. Question #{next}."
    end
  end

  test "a wrong lead wakes the clock at once", c do
    q = ask!(c.link, 1)
    other = Ontic.ToolsHelpers.seed!().pm

    for id <- [other.id, c.agent.id],
        do: {:ok, _} = Projects.update(:owner, project(c.link), %{lead_agent_id: id})

    take(c, q.code, [one(1, "noise")])
    assert [%{scheduled_at: at}] = all_enqueued(worker: SentryClock)
    assert DateTime.diff(DateTime.utc_now(), at) in 0..60
    assert %Link{} = again(c.link)
  end
end
