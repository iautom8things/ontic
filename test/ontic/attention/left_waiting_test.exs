defmodule Ontic.Attention.LeftWaitingTest do
  # A thread that says it waits on the owner and opens no card stands on Home, until they
  # write in it, a card opens or they say that nothing waits.
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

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
  test "the end of a live turn finds it, and a stopped turn does not", c do
    id = start!(c.pm)
    say!(id, "m-1", "!reply #{@reply}")
    await_event(id, {:turn_done, _})
    key = Threads.Starter.key(id)
    assert eventually(fn -> match?([%{summary: "It waits for your review."}], open_key(key)) end)

    other = start!(c.pm)
    say!(other, "m-2", "!reply #{@reply}\n!hang")
    await_event(other, {:message_done, _})
    :ok = Ontic.Runtime.stop_turn(other)
    await_event(other, {:turn_done, _})
    refute eventually(fn -> open_key(key) != [] end, 500)
  end

  defp thread!(project) do
    {:ok, thread} = Threads.create(project, %{})
    thread
  end
end
