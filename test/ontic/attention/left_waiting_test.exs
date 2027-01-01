defmodule Ontic.Attention.LeftWaitingTest do
  # A reply that seems to wait on the owner shows nowhere. An agent is asked about it, once.
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  import Ecto.Query, only: [from: 2]
  import Ontic.ToolsHelpers

  alias Ontic.{Attention, Holds, Identity, Ledger, Pending, Repo, Threads, Workers}
  alias Ontic.Attention.LeftWaiting
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.Turn

  @reply "The harbor page is ready. It waits for your review."

  setup do
    %{pm: pm, worker: worker, triage: triage} = seed!()
    {:ok, pm: pm, worker: worker, project: triage, session: session!(pm)}
  end

  defp events(text),
    do: [%{event: {:text_delta, %{message_id: "a-1", text: text}}, at: DateTime.utc_now()}]

  defp ends(session, reply, seq \\ 1) do
    LeftWaiting.turn_ended(session, seq, LeftWaiting.said(session, events(reply)))
    settle_tasks()
  end

  # Only this test's own tasks, since others run beside it.
  defp settle_tasks do
    for pid <- Task.Supervisor.children(Ontic.Attention.Tasks), self() in callers(pid) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 10_000
    end

    :ok
  end

  # A task names its callers once it runs, so one that has not begun is asked again.
  defp callers(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, words} -> words[:"$callers"] || callers(pid)
      nil -> []
    end
  end

  # Ontic's own model, which answers `said` and tells the test what it read.
  defp model(said) do
    test = self()

    Ontic.TestEnv.put(Ontic.House,
      enabled: true,
      runner: fn pick, _system, input ->
        send(test, {:read, pick, Jason.decode!(input)})

        if is_binary(said),
          do: {:error, said},
          else: {:ok, %{text: Jason.encode!(said), usage: %{}}}
      end
    )
  end

  defp told!(agent, attrs, turn \\ [by: :peer, via: "messages.send"]) do
    session = session!(agent, Map.put(Map.new(attrs), :turn, 0))

    Repo.insert!(%Turn{
      session_id: session.id,
      seq: 1,
      by: turn[:by],
      via: turn[:via],
      started_at: DateTime.utc_now()
    })

    session
  end

  defp asked_turn(session, seq) do
    %Turn{
      session_id: session.id,
      seq: seq,
      by: :system,
      via: "Waiting on you",
      started_at: DateTime.utc_now()
    }
  end

  # A worker, started by the session `starter` when there is one.
  defp worker!(c, starter, attrs \\ %{}) do
    ref = "lw-#{System.unique_integer([:positive])}"
    session = session!(c.worker, %{kind: :worker, ticket_ref: ref})

    row = %Workers.Worker{
      ticket_ref: ref,
      repo: "/srv/harbor",
      status: :started,
      session_id: session.id,
      session_ids: [session.id],
      started_by_session_id: starter && starter.id
    }

    {:ok, _} =
      Ledger.transact({:system, :test}, "A worker", fn _change ->
        {:ok, Repo.insert!(struct!(row, attrs))}
      end)

    session
  end

  # The questions of Ontic that the program got.
  defp asks(log),
    do: Enum.filter(Ontic.FakeHarness.prompts(log), &(&1["text"] =~ "[Ontic: Waiting on you]"))

  # The questions the thread of `session` got.
  defp asked(session) do
    key = Threads.Starter.key(session.id)

    Repo.all(from r in Inbox.Row, where: r.via == "Waiting on you", order_by: r.inserted_at)
    |> Enum.filter(&(Threads.Starter.key(&1.session_id) == key))
  end

  defp nowhere!(session) do
    assert Pending.open_for(:report, "thread", Threads.Starter.key(session.id)) == []
    state = Attention.state(cards: [], agents: false, fleet: false)
    refute Enum.any?(state.rows, &LeftWaiting.row?/1)
  end

  defp card!(session) do
    row = %{
      agent_id: session.agent_id,
      session_id: session.id,
      project_id: session.project_id,
      turn: 1
    }

    options = [%{"label" => "Yes"}, %{"label" => "No"}]

    {:ok, hold} =
      Holds.open_decision_ask(row, %{topic: "Name", question: "Now?", options: options})

    settle_tasks()
    hold
  end

  defp writes(session, by, from \\ nil) do
    id = "m-#{System.unique_integer([:positive])}"
    {:ok, _row} = Inbox.put(session.id, %{message_id: id, by: by, text: "Yes.", from: from})
    settle_tasks()
  end

  @tag spec: "ontic.attention.left_waiting"
  test "the same words bring one question until the owner writes, and new words bring one more",
       c do
    ends(c.session, @reply)
    ends(c.session, @reply)
    assert [%{text: text}] = asked(c.session)
    assert text =~ "something waits on #{Identity.display_name()}"
    assert text =~ "decisions_ask"
    nowhere!(c.session)

    ends(c.session, "Waiting on you:\n- A name\n- A yes")
    assert [_first, _second] = asked(c.session)

    Repo.insert!(%Turn{
      session_id: c.session.id,
      seq: 2,
      by: :owner,
      started_at: DateTime.utc_now()
    })

    ends(c.session, @reply, 2)
    assert [_first, _second, _third] = asked(c.session)
  end

  @tag spec: "ontic.attention.left_waiting"
  test "nobody is asked while a card is open or once the owner wrote", c do
    card!(c.session)
    ends(c.session, @reply)
    assert [] = asked(c.session)

    other = session!(c.pm, %{thread_id: thread!(c.project).id})
    writes(other, :owner)
    ends(other, @reply)
    assert [] = asked(other)
  end

  @tag spec: "ontic.attention.left_waiting"
  test "a reply that names an open card, or speaks of one the project has, brings no question",
       c do
    %{ref: ref} = card!(session!(c.pm, %{thread_id: thread!(c.project).id}))
    lead = session!(c.pm, %{thread_id: thread!(c.project).id})

    ends(lead, "Card #{ref} waits on you.")
    ends(lead, "The price waits on you, its card stands on Home.")
    ends(lead, "It waits on you as pine/h-7.")
    assert [] = asked(lead)

    ends(lead, "The price waits on you.")
    assert [_question] = asked(lead)
  end

  @tag spec: "ontic.attention.left_waiting"
  test "the starter of a worker is asked, also once the worker ended", c do
    starter = session!(c.pm, %{thread_id: thread!(c.project).id})
    reply = "The pages are drawn. The next step waits for #{Identity.display_name()}'s look."

    for status <- [:idle, :ended] do
      worker = worker!(c, starter)
      Repo.update!(Ecto.Changeset.change(worker, status: status))
      ends(worker, reply)

      assert [] = asked(worker)
      assert %{text: text} = List.last(asked(starter))
      assert text =~ "worker #{worker.ticket_ref}"
      assert text =~ "workers_read"
      nowhere!(worker)
    end

    assert length(asked(starter)) == 2
  end

  @tag spec: "ontic.attention.left_waiting"
  test "a worker that nobody here started is asked itself, and so is one the owner writes with",
       c do
    reply = "The pull request waits for #{Identity.display_name()}."
    alone = worker!(c, nil)
    ends(alone, @reply)
    assert [] = asked(alone)
    ends(alone, reply)
    assert [_question] = asked(alone)

    # No link leads to the machine its starter is on.
    far = worker!(c, nil, started_by_remote: %{"peer" => "nowhere", "session_id" => "s-1"})
    ends(far, reply)
    assert [_question] = asked(far)

    starter = session!(c.pm, %{thread_id: thread!(c.project).id})
    talks = worker!(c, starter)
    Repo.insert!(%Turn{session_id: talks.id, seq: 2, by: :owner, started_at: DateTime.utc_now()})
    ends(talks, @reply, 2)
    assert [_question] = asked(talks)
    assert [] = asked(starter)
  end

  # The fifteen replies that stood on Home on the first day, in invented words: how each was
  # answered, and what the model said. None waited on the owner.
  @first_day [
    {:owner, "yes", "All four checks run. Then the page waits for your review."},
    {:owner, "yes", "It goes on. Your answer on the color would be enough, let me know."},
    {:owner, "yes", "The harbor map is live. Let me know if the blue is too dark."},
    {:owner, "yes", "Both lists are sorted. Let me know when you want them merged."},
    {:owner, "yes", "The card about the pier is open and needs your answer."},
    {:owner, "yes", "I wait for the other agent, then the draft needs your review."},
    {:owner, "yes", "The update is out. Please check it when you are at the desk."},
    {:ontic, "yes", "The timer rang. Your choice of a name is still open."},
    {:ontic, "yes", "The pull request is green and waits for your merge."},
    {:ontic, "unsure", "The build is through. Tell me which one to take next."},
    {:agent, "yes", "The review is done, NAME can look at it."},
    {:agent, "yes", "The test server waits for NAME to sign in."},
    {:agent, "yes", "The plan is written, and NAME has to say yes to it."},
    {:worker, "yes", "The first prototype is ready. The next step is for NAME to look at it."},
    {:worker, "yes", "The second prototype is ready. NAME needs to pick one of the two."}
  ]

  @tag spec: "ontic.attention.left_waiting"
  test "none of the first day's replies reaches Home, and each brings one question at most", c do
    for {from, answer, words} <- @first_day do
      reply = String.replace(words, "NAME", Identity.display_name())
      model(%{answer: answer, sentence: reply})
      starter = session!(c.pm, %{thread_id: thread!(c.project).id})
      attrs = %{thread_id: thread!(c.project).id}

      session =
        case from do
          :owner -> session!(c.pm, attrs)
          :agent -> told!(c.pm, attrs)
          :ontic -> told!(c.pm, attrs, by: :system, via: "watches")
          :worker -> worker!(c, starter)
        end

      for _again <- 1..2, do: ends(session, reply)

      to = if from == :worker, do: starter, else: session
      assert {words, 1} == {words, length(asked(to))}
      assert {words, 1} == {words, length(asked(session)) + length(asked(starter))}
      nowhere!(session)
    end
  end

  @tag spec: "ontic.attention.left_waiting"
  test "the end of a live turn asks the agent once, and a stopped turn does not", c do
    id = start!(c.pm)
    say!(id, "m-1", "!reply #{@reply}")
    await_event(id, {:turn_done, _})
    assert eventually(fn -> length(asks(c.log)) == 1 end)

    # It answers "ok" and opens nothing, and nobody asks again.
    await_event(id, {:turn_done, _})
    settle_tasks()
    refute eventually(fn -> length(asks(c.log)) > 1 end, 500)

    other = start!(c.pm)
    say!(other, "m-2", "!reply #{@reply}\n!hang")
    await_event(other, {:message_done, _})
    :ok = Ontic.Runtime.stop_turn(other)
    await_event(other, {:turn_done, _})
    refute eventually(fn -> length(asks(c.log)) > 1 end, 500)
  end

  @tag spec: "ontic.attention.left_waiting"
  test "what the agent says to the question is not read again", c do
    Repo.insert!(asked_turn(c.session, 2))
    ends(c.session, "It still waits for your review.", 2)
    assert [] = asked(c.session)
    refute_received {:read, _pick, _input}
  end

  @tag spec: "ontic.attention.left_waiting"
  test "the count says by program what was read, asked and answered with a card", c do
    since = DateTime.add(DateTime.utc_now(), -1, :minute)
    [card, quiet] = for _n <- 1..2, do: session!(c.pm, %{thread_id: thread!(c.project).id})

    model(%{answer: "yes", sentence: "It waits for your review."})
    for session <- [card, quiet], do: ends(session, @reply)
    [%{session_id: id}] = asked(card)
    card!(Repo.get!(Ontic.Sessions.Session, id))
    model(%{answer: "no"})
    ends(c.session, @reply)

    assert LeftWaiting.counts(since)[to_string(card.harness)] ==
             %{"asked" => 2, "card" => 1, "model yes" => 2, "model no" => 1}
  end

  @tag spec: "ontic.attention.left_waiting"
  @tag spec: "ontic.house.req.reads_reply"
  test "the model reads soft words, and its yes, no and unsure decide", c do
    soft = "The page is done.\nLet me know which color you want, and I go on."

    for {said, questions} <- [
          {%{answer: "yes", sentence: "Let me know which color you want, and I go on."}, 1},
          {%{answer: "no"}, 0},
          {%{answer: "unsure"}, 1},
          {%{answer: "yes", sentence: "Words that the reply does not hold."}, 1},
          {"it gave no answer within 30 seconds", 1},
          {%{answer: "perhaps"}, 1}
        ] do
      model(said)
      session = session!(c.pm, %{thread_id: thread!(c.project).id})
      ends(session, soft)
      assert_received {:read, %{restricted: true, timeout: 30_000}, %{"answers" => asker}}
      assert asker == "a message of the owner"
      assert {said, length(asked(session))} == {said, questions}
    end

    assert ["no", "unsure", "yes", "yes", nil, nil] =
             from(r in Ontic.House.Run, where: r.task == "reads_reply", select: r.answer)
             |> Repo.all()
             |> Enum.sort_by(&{&1 == nil, &1})

    assert Ontic.House.runs_today() == 0
  end

  @tag spec: "ontic.attention.left_waiting"
  test "without a model the words alone count, and its no takes them back", c do
    model("it did not start")
    ends(c.session, "All is done. Nothing waits on you.")
    ends(c.session, "Not waiting for you: the checks run by themselves.")
    assert [] = asked(c.session)
    ends(c.session, @reply)
    assert [_question] = asked(c.session)

    other = session!(c.pm, %{thread_id: thread!(c.project).id})
    model(%{answer: "no"})
    ends(other, @reply)
    assert [] = asked(other)
  end

  @tag spec: "ontic.attention.left_waiting"
  test "after an agent's message only the owner's name counts when the model is unsure", c do
    model("it did not start")
    other = told!(c.pm, %{thread_id: thread!(c.project).id})
    ends(other, @reply)
    assert [] = asked(other)

    model(%{answer: "unsure"})
    lead = told!(c.pm, %{thread_id: thread!(c.project).id})
    ends(lead, @reply)
    assert_received {:read, _pick, %{"answers" => "a message of another agent"}}
    assert [] = asked(lead)

    ends(lead, "The harbor page waits for #{Identity.display_name()}.")
    assert [_question] = asked(lead)
  end

  @tag spec: "ontic.attention.left_waiting"
  test "a reply with no such words and a thread with a card cost no run", c do
    model(%{answer: "yes", sentence: "It is done."})
    ends(c.session, "It is done. All checks are green.")
    ends(c.session, "I wait for the other agent's review and for the checks. Then I merge it.")
    card!(c.session)
    ends(c.session, @reply)
    refute_received {:read, _pick, _input}
  end

  @tag spec: "ontic.house.req.reads_reply"
  test "each domain's own model reads the reply, never that of the other one", c do
    model(%{answer: "yes", sentence: "It waits for your review."})
    :ok = Ontic.House.save_pick(:work, :claude, "work", "haiku")
    personal = %{c.session | domain: :personal, profile: "personal"}
    Ontic.House.Waits.ask(personal, @reply, :owner)
    refute_received {:read, %{profile: "work"}, _input}
    assert {:yes, _sentence} = Ontic.House.Waits.ask(c.session, @reply, :owner)
    assert_received {:read, %{profile: "work"}, _input}
  end

  defp thread!(project) do
    {:ok, thread} = Threads.create(project, %{})
    thread
  end
end
