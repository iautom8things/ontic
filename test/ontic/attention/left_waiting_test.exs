defmodule Ontic.Attention.LeftWaitingTest do
  # A thread that says it waits on the owner and opens no card stands on Home, until they
  # write in it, a card opens or they say that nothing waits.
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  import Ecto.Query, only: [from: 2]
  import Ontic.ToolsHelpers

  alias Ontic.{Attention, Holds, Identity, Pending, Repo, Threads}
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
    for pid <- Task.Supervisor.children(Ontic.Attention.Tasks),
        {:dictionary, words} <- [Process.info(pid, :dictionary)],
        self() in List.wrap(words[:"$callers"]) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 10_000
    end

    :ok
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

  defp told!(agent, attrs \\ %{}) do
    session = session!(agent, Map.put(Map.new(attrs), :turn, 0))

    Repo.insert!(%Turn{
      session_id: session.id,
      seq: 1,
      by: :peer,
      via: "messages.send",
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

  # The questions of Ontic that the program got.
  defp asks(log),
    do: Enum.filter(Ontic.FakeHarness.prompts(log), &(&1["text"] =~ "[Ontic: Waiting on you]"))

  defp open(session), do: open_key(Threads.Starter.key(session.id))
  defp open_key(key), do: Pending.open_for(:report, "thread", key)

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
  test "the thread stands on Home once, with its newest words, and no button for all takes it",
       c do
    ends(c.session, @reply)
    assert [item] = open(c.session)
    assert item.summary == "It waits for your review."
    assert item.agent_id == c.session.agent_id

    ends(c.session, @reply)
    assert [%{id: id}] = open(c.session)
    assert id == item.id

    ends(c.session, "Waiting on you:\n- A name\n- A yes")

    assert [%{summary: "Waiting on you:", refs: %{"more" => "A name\nA yes"}} = newer] =
             open(c.session)

    state = Attention.state(cards: [], agents: false, fleet: false)
    assert row = Enum.find(state.rows, &(&1.data[:item] && &1.data.item.id == newer.id))
    assert LeftWaiting.row?(row)
    assert row.data.place == %{label: "Open thread", path: "/sessions/" <> c.session.id}

    later = DateTime.add(DateTime.utc_now(), 5, :day)
    assert %{thumbs_up: [], ack: [], stale: []} = Attention.batch_candidates([row], now: later)
    assert {:error, :unsafe_item} = Attention.batch_ack([newer.id])
  end

  @tag spec: "ontic.attention.left_waiting"
  test "it leaves when the owner writes, and an agent's message leaves it", c do
    ends(c.session, @reply)
    writes(c.session, :peer, %{session_id: session!(c.pm).id, via: "messages.send"})
    assert [item] = open(c.session)

    writes(c.session, :owner)
    assert [] = open(c.session)
    assert Pending.get(item.id).receipt == "You wrote in the thread."
  end

  @tag spec: "ontic.attention.left_waiting"
  test "it leaves when a card opens, and a thread with an open card gets none", c do
    ends(c.session, @reply)
    assert [_item] = open(c.session)
    card!(c.session)
    assert [] = open(c.session)

    ends(c.session, @reply)
    assert [] = open(c.session)
  end

  @tag spec: "ontic.attention.left_waiting"
  test "an archived or settled thread leaves too", c do
    for away <- [&Threads.archive/1, &Threads.settle/1] do
      {:ok, thread} = Threads.create(c.project, %{title: "Open the harbor"})
      session = session!(c.pm, %{thread_id: thread.id, status: :ended})
      ends(session, @reply)
      assert [item] = open_key("thread:" <> thread.id)
      state = Attention.state(cards: [], agents: false, fleet: false)

      assert Enum.any?(
               state.rows,
               &(&1.id == "item-" <> item.id and &1.data.said_in == "Open the harbor")
             )

      {:ok, _thread} = away.(thread)
      settle_tasks()
      assert [] = open_key("thread:" <> thread.id)
    end
  end

  @tag spec: "ontic.attention.left_waiting"
  test "a reply to an agent, a helper and a thread the owner wrote in since get none", c do
    answer = session!(c.pm, %{turn: 0})

    Repo.insert!(%Turn{
      session_id: answer.id,
      seq: 1,
      by: :peer,
      via: "messages.send",
      started_at: DateTime.utc_now()
    })

    ends(answer, @reply)
    assert [] = open(answer)

    assert LeftWaiting.said(%{c.session | kind: :helper}, events(@reply)) == nil

    writes(c.session, :owner)
    ends(c.session, @reply)
    assert [] = open(c.session)

    later = session!(c.pm, %{turn: 2})
    ends(later, @reply, 1)
    assert [] = open(later)
  end

  @tag spec: "ontic.attention.left_waiting"
  test "a card the reply names, or one of its project, is no case once it is open", c do
    %{ref: ref} = card!(session!(c.pm, %{thread_id: thread!(c.project).id}))
    lead = session!(c.pm, %{thread_id: thread!(c.project).id})

    ends(lead, "Card #{ref} waits on you.")
    ends(lead, "The price waits on you, its card stands on Home.")
    ends(lead, "It waits on you as pine/h-7.")
    assert [] = open(lead)

    ends(lead, "The price waits on you.")
    assert [%{summary: "The price waits on you."}] = open(lead)
  end

  @tag spec: "ontic.attention.left_waiting"
  test "a worker is found by the owner's name alone", c do
    ref = "lw-#{System.unique_integer([:positive])}"
    worker = session!(c.worker, %{kind: :worker, ticket_ref: ref})
    ends(worker, @reply)
    assert [] = open_key("worker:" <> ref)

    ends(worker, "The pull request waits for #{Identity.display_name()}.")
    assert [_item] = open_key("worker:" <> ref)
  end

  @tag spec: "ontic.attention.left_waiting"
  test "words that could not be checked for a secret are not kept, and the thread still stands",
       c do
    unfinished_secrets()
    ends(c.session, @reply)

    assert [%{summary: "It says that something waits on you."}] = open(c.session)
  end

  @tag spec: "ontic.attention.left_waiting"
  test "the end of a live turn finds it and asks the agent once, and a stopped turn does not",
       c do
    id = start!(c.pm)
    say!(id, "m-1", "!reply #{@reply}")
    await_event(id, {:turn_done, _})
    key = Threads.Starter.key(id)
    assert eventually(fn -> match?([%{summary: "It waits for your review."}], open_key(key)) end)

    assert eventually(fn -> length(asks(c.log)) == 1 end)
    assert [%{"text" => text}] = asks(c.log)
    assert text =~ "something waits on #{Identity.display_name()}"
    assert text =~ "decisions_ask"
    assert [%{refs: %{"asked" => true}}] = open_key(key)

    # It answers "ok" and opens nothing, so the thread stays, and nobody asks again.
    await_event(id, {:turn_done, _})
    settle_tasks()
    refute eventually(fn -> length(asks(c.log)) > 1 end, 500)
    assert [_item] = open_key(key)

    other = start!(c.pm)
    say!(other, "m-2", "!reply #{@reply}\n!hang")
    await_event(other, {:message_done, _})
    # The owner's message takes the first row off beside the turn.
    assert eventually(fn -> open_key(key) == [] end)
    :ok = Ontic.Runtime.stop_turn(other)
    await_event(other, {:turn_done, _})
    refute eventually(fn -> open_key(key) != [] end, 500)
  end

  @tag spec: "ontic.attention.left_waiting"
  test "the agent's answer that nothing waits takes it off, and its other words do not", c do
    ends(c.session, @reply)
    Repo.insert!(asked_turn(c.session, 2))
    ends(c.session, "It still waits for your review.", 2)
    assert [%{summary: "It waits for your review."} = item] = open(c.session)

    Repo.insert!(asked_turn(c.session, 3))
    ends(c.session, "Nothing waits.", 3)
    assert [] = open(c.session)
    assert Pending.get(item.id).receipt == "It said that nothing waits."

    # Said in a turn that Ontic did not ask for, it can speak to somebody else.
    other = session!(c.pm, %{thread_id: thread!(c.project).id})
    ends(other, @reply)
    Repo.insert!(%{asked_turn(other, 2) | via: "messages.send", by: :peer})
    ends(other, "Nothing waits.", 2)
    assert [_item] = open(other)
  end

  @tag spec: "ontic.attention.left_waiting"
  test "the count says by program how the threads came and how they left", c do
    since = DateTime.add(DateTime.utc_now(), -1, :minute)
    model(%{answer: "yes", sentence: "It waits for your review."})

    [card, wrote, tapped, stays, denied, unsure] =
      for _n <- 1..6, do: session!(c.pm, %{thread_id: thread!(c.project).id})

    for session <- [card, wrote, tapped, stays, denied], do: ends(session, @reply)
    model(%{answer: "unsure"})
    ends(unsure, @reply)

    for session <- [denied, unsure] do
      Repo.insert!(asked_turn(session, 2))
      ends(session, "Nothing waits.", 2)
    end

    card!(card)
    writes(wrote, :owner)
    [item] = open(tapped)
    {:ok, _item} = Attention.settle(item.id)
    model(%{answer: "no"})
    ends(c.session, @reply)

    assert LeftWaiting.counts(since)[to_string(card.harness)] == %{
             "rows" => 6,
             "card" => 1,
             "owner wrote" => 1,
             "tapped" => 1,
             "still open" => 1,
             "agent said nothing, model yes" => 1,
             "agent said nothing" => 1,
             "model yes" => 5,
             "model unsure" => 1,
             "model no" => 1
           }
  end

  @tag spec: "ontic.attention.left_waiting"
  @tag spec: "ontic.house.req.reads_reply"
  test "the model reads soft words, and its yes, no and unsure decide", c do
    soft = "The page is done.\nLet me know which color you want, and I go on."

    model(%{answer: "yes", sentence: "Let me know which color you want, and I go on."})
    ends(c.session, soft)
    assert_received {:read, %{restricted: true, timeout: 30_000}, %{"answers" => asker}}
    assert asker == "a message of the owner"

    assert [%{summary: "Let me know which color you want, and I go on."} = item] = open(c.session)
    assert %{"read" => "yes", "harness" => _} = item.refs
    writes(c.session, :owner)

    for {said, rows} <- [
          {%{answer: "no"}, 0},
          {%{answer: "unsure"}, 1},
          {%{answer: "yes", sentence: "Words that the reply does not hold."}, 1},
          {"it gave no answer within 30 seconds", 1},
          {%{answer: "perhaps"}, 1}
        ] do
      model(said)
      session = session!(c.pm, %{thread_id: thread!(c.project).id})
      ends(session, soft)
      items = open(session)
      assert {said, length(items)} == {said, rows}
      for item <- items, do: assert(item.summary =~ "Let me know which color")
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
    ends(c.session, @reply)
    assert [%{refs: %{"read" => "none"}}] = open(c.session)
    writes(c.session, :owner)

    ends(c.session, "All is done. Nothing waits on you.")
    ends(c.session, "Not waiting for you: the checks run by themselves.")
    assert [] = open(c.session)

    other = session!(c.pm, %{thread_id: thread!(c.project).id})
    model(%{answer: "no"})
    ends(other, @reply)
    assert [] = open(other)
  end

  @tag spec: "ontic.attention.left_waiting"
  test "after an agent's message only the owner's name counts when the model is unsure", c do
    model("it did not start")
    other = told!(c.pm, %{thread_id: thread!(c.project).id})
    ends(other, @reply)
    assert [] = open(other)

    model(%{answer: "unsure"})
    lead = told!(c.pm, %{thread_id: thread!(c.project).id})
    ends(lead, @reply)
    assert_received {:read, _pick, %{"answers" => "a message of another agent"}}
    assert [] = open(lead)

    ends(lead, "The harbor page waits for #{Identity.display_name()}.")
    assert [%{refs: %{"read" => "unsure"}}] = open(lead)
  end

  @tag spec: "ontic.attention.left_waiting"
  test "a reply with no such words and a thread with a card cost no run", c do
    model(%{answer: "yes", sentence: "It is done."})
    ends(c.session, "It is done. All checks are green.")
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
