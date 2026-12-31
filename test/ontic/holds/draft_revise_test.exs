defmodule Ontic.Holds.DraftReviseTest do
  # Ontic.Holds.Draft.revise/5 and the Approve that follows, against an mcpd that keeps its cards:
  # what goes out is the text on the screen they tapped, once, and it passed the secret screen.
  # The six rules of ontic.outbox.draft_revised each have a test here. The local backend's are in
  # delivery_test.exs.
  use Ontic.DataCase, async: true

  @moduletag :holds
  @moduletag spec: "ontic.outbox.draft_revised"

  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2, ctx: 1, use_secrets: 1]

  import Ontic.RuntimeCase, only: [eventually: 1]

  alias Ontic.{Attention, Ledger, Ontology, Repo, ScratchMcpd, Tools}
  alias Ontic.Holds.{Draft, Hold, Sender}
  alias Ontic.Ontology.Fact
  alias Ontic.Runtime.Inbox

  @me "ontic-session-1"
  @thursday "Zuri, the poller fix ships Thursday."
  @friday "Zuri, the poller fix ships Friday.\n\n* no other change "

  defmodule FakeSecrets do
    @moduledoc false
    @behaviour Ontic.Secrets

    @impl Ontic.Secrets
    def screen(text, _opts) do
      case :binary.match(text, "SCREEN-ME") do
        {start, length} -> {:found, [%{kind: "test-marker", start: start, length: length}]}
        :nomatch -> :clean
      end
    end
  end

  setup do
    use_secrets(impl: FakeSecrets)
    seeded = seed!()
    session = session!(seeded.pm, %{turn: 4})
    {:ok, seeded: seeded, session: session, mcpd: mcpd!()}
  end

  ## An mcpd with an inbox

  # Its cards wait like mcpd's: the call returns once its card is decided, and what ran is in
  # `sent`. `:show` changes how a card reads, and `:hide` keeps cards off the list.
  defp mcpd!(opts \\ []) do
    test = self()

    {:ok, inbox} =
      Agent.start_link(fn -> %{cards: [], closed: %{}, sent: [], n: 0, hide: false} end)

    show = opts[:show] || (& &1)

    client =
      ScratchMcpd.stub!(%{
        tools_call: &open_card(inbox, test, show, &1),
        cards: fn -> %{"cards" => listed(inbox), "draining" => false} end,
        decide: opts[:decide] || (&decide(inbox, &1)),
        outcome: &outcome(inbox, &1)
      })

    %{
      inbox: inbox,
      opts: [client: client, ready?: true, withdraws?: true, card_wait: 2_000]
    }
  end

  defp open_card(inbox, test, show, call) do
    caller = self()

    card =
      Agent.get_and_update(inbox, fn state ->
        n = state.n + 1

        card = %{
          "id" => "ap_#{n}",
          "client" => "ontic",
          "hold" => call.meta["hold"],
          "mount" => call.mount,
          "tool" => call.name,
          "risk" => "normal",
          "digest" => "sha256:#{:erlang.phash2(call.arguments)}",
          "editor" => editor(call.name, call.arguments)
        }

        entry = %{card: show.(card), pid: caller, arguments: call.arguments}
        {entry.card, %{state | n: n, cards: state.cards ++ [entry]}}
      end)

    send(test, {:card, card})
    ref = Process.monitor(test)

    receive do
      {:release, result} -> result
      {:DOWN, ^ref, :process, _pid, _reason} -> exit(:shutdown)
    end
  end

  defp editor("slack_post_message", %{"text" => text}),
    do: [%{"name" => "text", "value" => text}]

  defp editor("jira_add_comment", %{"body" => text}),
    do: [%{"name" => "comment", "value" => text}]

  defp editor(_tool, arguments) do
    for name <- ~w(summary description), value = arguments[name] do
      %{"name" => name, "value" => value}
    end
  end

  defp listed(inbox),
    do: Agent.get(inbox, &if(&1.hide, do: [], else: Enum.map(&1.cards, fn e -> e.card end)))

  # In one step, as mcpd decides: of two taps on one card the second finds none.
  defp decide(inbox, body), do: Agent.get_and_update(inbox, &decide_in(&1, body))

  defp decide_in(state, body) do
    entry =
      Enum.find(
        state.cards,
        &(&1.card["id"] == body["card"] or &1.card["hold"] == body["hold"])
      )

    cond do
      entry == nil ->
        {{404, %{"error" => "No card is waiting for that.", "refusal" => "not_found"}}, state}

      entry.card["digest"] != body["digest"] ->
        {{409, %{"error" => "The card changed.", "refusal" => "digest"}}, state}

      true ->
        answer = %{"ok" => true, "hold" => entry.card["hold"], "decision" => body["decision"]}
        {{200, answer}, closed(state, entry, body["decision"])}
    end
  end

  defp close(inbox, entry, decision),
    do: Agent.update(inbox, &closed(&1, entry, decision))

  defp closed(state, entry, decision) do
    {decided, outcome, result} =
      case decision do
        "approve" -> {"approved", "ok", ScratchMcpd.result("(Approved)\n\nposted")}
        "withdraw" -> {"withdrawn", "not_run", ScratchMcpd.result("Withdrawn by Ontic.", true)}
      end

    closed = %{
      "hold" => entry.card["hold"],
      "state" => "closed",
      "card" => entry.card["id"],
      "decision" => decided,
      "outcome" => outcome,
      "via" => "ontic",
      "modified" => false,
      "at" => "2026-12-04T09:13:00.000000Z"
    }

    send(entry.pid, {:release, result})
    sent = if decision == "approve", do: state.sent ++ [entry.arguments], else: state.sent
    closed = Map.put(state.closed, entry.card["hold"], closed)
    %{state | cards: state.cards -- [entry], closed: closed, sent: sent}
  end

  defp outcome(inbox, ref) do
    Agent.get(inbox, fn state ->
      cond do
        card = Enum.find(state.cards, &(&1.card["hold"] == ref)) ->
          %{"hold" => ref, "state" => "pending", "card" => card.card["id"]}

        closed = state.closed[ref] ->
          closed

        true ->
          %{"hold" => ref, "state" => "unknown"}
      end
    end)
  end

  defp sent(mcpd), do: Agent.get(mcpd.inbox, & &1.sent)

  ## Drafts

  defp draft!(session, args \\ %{}) do
    slack = %{
      "kind" => "slack_reply",
      "to" => "C0CASETRIAGE",
      "thread_ts" => "1764838800.000100",
      "body" => @thursday
    }

    args = if args["kind"], do: args, else: Map.merge(slack, args)
    {:ok, %{hold: ref}} = Tools.call(ctx(session), "outbox.draft", args)
    Repo.get_by!(Hold, ref: ref)
  end

  # A draft with its card in mcpd, as the queue leaves it.
  defp live!(session, mcpd, args \\ %{}) do
    hold = draft!(session, args)
    {:ok, [_ | _]} = queue(mcpd)
    ref = hold.ref
    assert_receive {:card, %{"hold" => ^ref} = card}
    {Repo.reload!(hold), card}
  end

  defp queue(mcpd),
    do: Sender.run(DateTime.utc_now(), [draining?: false, connected?: true] ++ mcpd.opts)

  defp revise(hold, base, changes, mcpd, card \\ nil),
    do: Draft.revise(hold.ref, @me, base, changes, [card: card] ++ mcpd.opts)

  defp approve(hold, revision, mcpd, opts \\ []),
    do: Sender.approve(hold.ref, @me, [revision: revision] ++ opts ++ mcpd.opts)

  defp set!(hold, fields) do
    {:ok, _} =
      Ledger.transact(:owner, "Set for the test", fn _ ->
        {:ok, Repo.update_all(from(h in Hold, where: h.id == ^hold.id), set: fields)}
      end)

    Repo.reload!(hold)
  end

  defp fact!(seeded) do
    {:ok, node} =
      Ontology.create_node(:owner, %{kind: :person, name: "Zuri", project_id: seeded.triage.id})

    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "note",
        value: "ships Thursday",
        project_id: seeded.triage.id
      })

    {:ok, {_, fact}} =
      Ledger.transact(:owner, "Unreviewed for the test", fn _ ->
        {:ok, fact |> Ecto.Changeset.change(review: :unreviewed) |> Repo.update!()}
      end)

    fact
  end

  defp settled(hold, status) do
    assert eventually(fn -> Repo.reload!(hold).status == status end)
    Repo.reload!(hold)
  end

  defp texts(session), do: Enum.map(Inbox.waiting(session.id), & &1.text)

  ## What must never break

  test "the changed text goes out once, byte for byte, and confirms no cited fact", %{
    seeded: seeded,
    session: session,
    mcpd: mcpd
  } do
    fact = fact!(seeded)
    {hold, card} = live!(session, mcpd, %{"cites" => [fact.ref]})
    assert Attention.signoff(hold).approve == "Approve and confirm 1 fact"

    assert {:ok, %Hold{status: :pending, card_state: :withdrawn, revision: 1} = edited} =
             revise(hold, 0, %{"body" => @friday}, mcpd, card)

    assert %{"body" => @friday, "edited" => true} = edited.payload
    assert Attention.signoff(edited).approve == "Approve"

    # The old card is gone, and nothing makes a new one but their tap.
    assert listed(mcpd.inbox) == []
    assert {:ok, []} = queue(mcpd)
    assert texts(session) == []

    assert approve(hold, 1, mcpd) == {:ok, :decided}
    sent = settled(hold, :sent)
    assert [%{"text" => @friday}] = sent(mcpd)
    assert sent.result == @friday
    assert Repo.get!(Fact, fact.id).review == :unreviewed

    # The agent hears once, and only of what went out.
    assert eventually(fn -> texts(session) != [] end)
    assert [heard] = texts(session)
    assert heard =~ "edited your draft before it went out"
    assert heard =~ "They changed the message. It went out as:\n\n" <> @friday

    assert {:error, {:decided, :sent}} = approve(hold, 1, mcpd)
    assert length(sent(mcpd)) == 1
  end

  test "a tap on another version than the draft holds sends nothing", %{
    session: session,
    mcpd: mcpd
  } do
    {hold, card} = live!(session, mcpd)
    assert approve(hold, 1, mcpd, card: card) == {:error, :changed}

    {:ok, _} = revise(hold, 0, %{"body" => @friday}, mcpd, card)
    assert approve(hold, 0, mcpd, card: card) == {:error, :changed}
    # A page of an older Ontic names no version.
    assert Sender.approve(hold.ref, @me, mcpd.opts) == {:error, :changed}
    assert revise(hold, 0, %{"body" => "Another."}, mcpd) == {:error, :changed}

    {:ok, _} = revise(hold, 1, %{"body" => "Third."}, mcpd)
    assert approve(hold, 1, mcpd) == {:error, :changed}

    assert sent(mcpd) == []
    refute_received {:card, _}
    assert %{status: :pending, revision: 2, payload: %{"body" => "Third."}} = Repo.reload!(hold)
  end

  test "of a tap and a change at the same time, one wins, and no text goes out unseen", %{
    session: session,
    mcpd: mcpd
  } do
    hold = draft!(session)
    {:ok, _} = revise(hold, 0, %{"body" => @friday}, mcpd)

    results =
      [
        fn -> approve(hold, 1, mcpd) end,
        fn -> approve(hold, 1, mcpd) end,
        fn -> revise(hold, 1, %{"body" => "Third."}, mcpd) end,
        fn -> revise(hold, 1, %{"body" => "Fourth."}, mcpd) end
      ]
      |> Enum.map(&Task.async/1)
      |> Task.await_many(15_000)

    revised? = Enum.any?(results, &match?({:ok, %Hold{revision: 2}}, &1))

    case Repo.reload!(hold) do
      %{revision: 2, status: :pending} ->
        assert revised?
        assert sent(mcpd) == []

      %{revision: 1} ->
        refute revised?
        assert [%{"text" => @friday}] = sent(mcpd)
    end
  end

  test "a change between the tap's read and its claim sends nothing", %{
    session: session,
    mcpd: mcpd
  } do
    hold = draft!(session)
    {:ok, _} = revise(hold, 0, %{"body" => @friday}, mcpd)

    # The other change lands right after the tap read the draft.
    after_read(hold, fn -> {:ok, _} = revise(hold, 1, %{"body" => "Unseen."}, mcpd) end)

    assert approve(hold, 1, mcpd) == {:error, :changed}
    assert_received :read
    assert sent(mcpd) == []
    refute_received {:card, _}
    assert %{revision: 2, status: :pending} = Repo.reload!(hold)
  end

  test "a change between the tap's claim and its card sends nothing", %{
    session: session,
    mcpd: mcpd
  } do
    # Its first card expired, and the hold keeps how that card looked.
    {hold, card} = live!(session, mcpd)
    expire!(mcpd, card)
    assert eventually(fn -> Repo.reload!(hold).card_state == :expired end)
    hold = set!(hold, digest: card["digest"])

    # The tap has claimed the draft, and the call with its fresh card cannot start yet.
    :ok = :sys.suspend(Sender)

    {tap, revised} =
      try do
        tap = Task.async(fn -> approve(hold, 0, mcpd) end)
        assert eventually(fn -> Repo.reload!(hold).card_state == :live end)
        {tap, revise(hold, 0, %{"body" => @friday}, mcpd)}
      after
        :sys.resume(Sender)
      end

    assert {:ok, %Hold{revision: 1}} = revised
    assert {:error, _} = Task.await(tap, 15_000)
    refute_receive {:card, _}, 300
    assert sent(mcpd) == []
    assert %{revision: 1, status: :pending} = Repo.reload!(hold)
  end

  # mcpd drops the card, as it does after its hours.
  defp expire!(mcpd, card) do
    pid =
      Agent.get_and_update(mcpd.inbox, fn state ->
        entry = Enum.find(state.cards, &(&1.card["id"] == card["id"]))
        {entry.pid, %{state | cards: state.cards -- [entry]}}
      end)

    send(pid, {:release, ScratchMcpd.result("Approval expired", true)})
  end

  # Runs `fun` once, when this process has read `hold`.
  defp after_read(hold, fun) do
    test = self()
    id = {__MODULE__, hold.id}

    handler = fn _event, _measures, query, _config ->
      if self() == test and query.source == "holds" and String.starts_with?(query.query, "SELECT") do
        :telemetry.detach(id)
        fun.()
        send(test, :read)
      end
    end

    :ok = :telemetry.attach(id, [:ontic, :repo, :query], handler, nil)
    on_exit(fn -> :telemetry.detach(id) end)
  end

  test "the text stays as it is while a card may be live in mcpd", %{session: session, mcpd: mcpd} do
    {hold, card} = live!(session, mcpd)

    # An older mcpd cannot withdraw a card.
    older = put_in(mcpd.opts[:withdraws?], false)
    assert revise(hold, 0, %{"body" => @friday}, older, card) == {:error, :no_withdraw}

    # One it does not know as the card on the screen stays.
    other = %{card | "digest" => "sha256:other"}
    assert {:error, {:refused, "digest", _}} = revise(hold, 0, %{"body" => @friday}, mcpd, other)

    assert %{revision: 0, card_state: :live, payload: %{"body" => @thursday}} =
             Repo.reload!(hold)

    assert [^card] = listed(mcpd.inbox)

    # An mcpd that does not answer keeps the draft too.
    away = mcpd!(decide: fn _ -> {:transport_error, :econnrefused} end)
    assert {:error, {:failing, _}} = revise(hold, 0, %{"body" => @friday}, away, card)
    assert %{revision: 0, card_state: :live} = Repo.reload!(hold)
  end

  test "a card that goes live during the change refuses the change", %{
    session: session,
    mcpd: mcpd
  } do
    hold = draft!(session)
    {:ok, _} = Registry.register(Ontic.Holds.Sender.Calls, hold.id, nil)
    change = Task.async(fn -> revise(hold, 0, %{"body" => @friday}, mcpd) end)

    # It waits for the call that this test stands for. The queue takes the draft meanwhile.
    refute Task.yield(change, 200)
    set!(hold, card_state: :live)
    Registry.unregister(Ontic.Holds.Sender.Calls, hold.id)

    assert Task.await(change) == {:error, :changed}
    assert %{revision: 0, payload: %{"body" => @thursday}} = Repo.reload!(hold)
    assert Draft.versions(hold) == []
  end

  test "an approval that lands first wins, and the change is not saved", %{
    session: session,
    mcpd: mcpd
  } do
    {hold, card} = live!(session, mcpd)
    assert approve(hold, 0, mcpd, card: card) == {:ok, :decided}

    assert {:error, reason} = revise(hold, 0, %{"body" => @friday}, mcpd, card)
    assert reason in [:already_approved, {:decided, :sent}]

    settled(hold, :sent)
    assert [%{"text" => @thursday}] = sent(mcpd)
    assert Draft.versions(hold) == []
  end

  test "mcpd's not found on an approved card is an approval, not a free draft", %{
    session: session,
    mcpd: mcpd
  } do
    {hold, card} = live!(session, mcpd)
    ref = hold.ref

    # The write still runs, so Ontic has not heard of it.
    running =
      ScratchMcpd.stub!(%{
        decide: fn _ -> {404, %{"error" => "No card waits.", "refusal" => "not_found"}} end,
        outcome: fn ^ref -> %{"hold" => ref, "state" => "approved", "decision" => "approved"} end
      })

    running = put_in(mcpd.opts[:client], running)
    assert revise(hold, 0, %{"body" => @friday}, running, card) == {:error, :already_approved}
    assert %{revision: 0, card_state: :live} = Repo.reload!(hold)
  end

  test "a stop after the withdrawal or after the new card sends nothing", %{
    session: session,
    mcpd: mcpd
  } do
    {hold, card} = live!(session, mcpd)

    # Ontic stops between the withdrawal and the change: the first text waits for a tap.
    assert Sender.take_back(hold, @me, [card: card] ++ mcpd.opts) == :ok
    assert Sender.reconcile(mcpd.opts) == :ok
    assert {:ok, []} = queue(mcpd)
    assert %{revision: 0, status: :pending, card_state: :withdrawn} = Repo.reload!(hold)

    # The new card does not appear in time: it waits for a tap of its own.
    {:ok, _} = revise(hold, 0, %{"body" => @friday}, mcpd)
    Agent.update(mcpd.inbox, &%{&1 | hide: true})
    assert approve(hold, 1, mcpd, card_wait: 0) == {:ok, :submitted}
    assert_receive {:card, %{"id" => "ap_2"}}
    assert Sender.reconcile(mcpd.opts) == :ok
    assert {:ok, []} = queue(mcpd)
    assert sent(mcpd) == []
    assert %{status: :pending, card_state: :live} = Repo.reload!(hold)

    # That tap decides the same card, and no other one is made.
    Agent.update(mcpd.inbox, &%{&1 | hide: false})
    assert approve(hold, 1, mcpd) == {:ok, :decided}
    settled(hold, :sent)
    assert [%{"text" => @friday}] = sent(mcpd)
    refute_received {:card, _}
  end

  test "an answer to the old card settles nothing for the new text", %{
    session: session,
    mcpd: mcpd
  } do
    hold = draft!(session)
    {:ok, _} = revise(hold, 0, %{"body" => @friday}, mcpd)

    assert Draft.sent!(hold, %{final: @thursday, via: :ontic}) == :decided
    assert Draft.failed!(hold, "It failed.") == :decided
    assert %{status: :pending, revision: 1} = Repo.reload!(hold)

    # The same from the old card's call, should it outlive the change.
    {other, _card} = live!(session, mcpd, %{"body" => "Another draft."})
    [entry] = Agent.get(mcpd.inbox, & &1.cards)
    set!(other, revision: 1, card_state: :withdrawn)
    call = Process.monitor(entry.pid)
    close(mcpd.inbox, entry, "approve")
    assert_receive {:DOWN, ^call, :process, _pid, _reason}
    assert %{status: :pending, card_state: :withdrawn} = Repo.reload!(other)
  end

  test "a card that shows another text is withdrawn, and nothing is sent", %{session: session} do
    cut = fn card ->
      update_in(card, ["editor", Access.at(0), "value"], &String.trim_trailing/1)
    end

    mcpd = mcpd!(show: cut)
    hold = draft!(session)
    {:ok, _} = revise(hold, 0, %{"body" => @friday}, mcpd)

    assert approve(hold, 1, mcpd) == {:error, :card_differs}
    assert listed(mcpd.inbox) == []
    assert sent(mcpd) == []
    assert eventually(fn -> Repo.reload!(hold).card_state == :withdrawn end)
    assert Repo.reload!(hold).status == :pending
  end

  test "new text passes the same screen, and its result replaces the old one", %{
    session: session,
    mcpd: mcpd
  } do
    hold = draft!(session)

    {:ok, flagged} = revise(hold, 0, %{"body" => "The key is SCREEN-ME"}, mcpd)

    assert Draft.notices(flagged) == [
             "Possible secret in the message. Read it before you approve."
           ]

    assert [%{screen: %{}}, %{screen: %{"flagged" => [_]}}] = Draft.versions(hold)

    # What went out may hold a secret, so the agent reads where, not what.
    assert approve(hold, 1, mcpd) == {:ok, :decided}
    settled(hold, :sent)
    assert eventually(fn -> texts(session) != [] end)
    assert [heard] = texts(session)
    assert heard =~ "They changed the message."
    refute heard =~ "SCREEN-ME"

    other = draft!(session, %{"body" => "SCREEN-ME"})
    assert [_] = Draft.notices(other)
    {:ok, clean} = revise(other, 0, %{"body" => "No key."}, mcpd)
    assert Draft.notices(clean) == []
  end

  ## Versions and fields

  test "Undo adds the first text as a new version, which confirms the facts again", %{
    seeded: seeded,
    session: session,
    mcpd: mcpd
  } do
    fact = fact!(seeded)
    hold = draft!(session, %{"cites" => [fact.ref]})
    {:ok, _} = revise(hold, 0, %{"body" => @friday}, mcpd)
    [first, second] = Draft.versions(hold)

    assert %{n: 0, by: :agent, fields: %{"body" => @thursday}} = first
    assert %{n: 1, by: :owner, actor: @me, fields: %{"body" => @friday}} = second

    {:ok, undone} = revise(hold, 1, first.fields, mcpd)
    assert undone.revision == 2
    refute undone.payload["edited"]
    assert Attention.signoff(undone).approve == "Approve and confirm 1 fact"

    # The same text again is no version.
    assert {:ok, %{revision: 2}} = revise(hold, 2, first.fields, mcpd)
    assert Enum.map(Draft.versions(hold), & &1.n) == [0, 1, 2]

    assert approve(hold, 2, mcpd) == {:ok, :decided}
    settled(hold, :sent)
    assert [%{"text" => @thursday}] = sent(mcpd)
    assert Repo.get!(Fact, fact.id).review == :confirmed
    assert eventually(fn -> texts(session) != [] end)
    refute hd(texts(session)) =~ "edited"
  end

  test "each Undo goes one step further back", %{session: session, mcpd: mcpd} do
    hold = draft!(session)
    {:ok, _} = revise(hold, 0, %{"body" => "Second."}, mcpd)
    {:ok, _} = revise(hold, 1, %{"body" => "Third."}, mcpd)

    undo = fn revision ->
      if version = Draft.before(Draft.versions(hold)) do
        {:ok, hold} = revise(hold, revision, version.fields, mcpd)
        hold.payload["body"]
      end
    end

    assert Enum.map(2..4, undo) == ["Second.", @thursday, nil]
  end

  test "a Jira draft takes new text for its own fields and keeps the rest", %{
    session: session,
    mcpd: mcpd
  } do
    issue =
      draft!(session, %{
        "kind" => "jira_create",
        "to" => "PROJ",
        "issue_type" => "Task",
        "summary" => "Fix the poller",
        "labels" => ["ops"]
      })

    {:ok, issue} = revise(issue, 0, %{"summary" => "Fix the poll"}, mcpd)
    assert issue.payload["body"] == "[Task] Fix the poll"
    assert {"jira", "jira_create_issue", arguments} = Draft.mcpd_call(issue)

    assert %{"summary" => "Fix the poll", "labels" => ["ops"], "project_key" => "PROJ"} =
             arguments

    # The old preview never becomes a description.
    refute Map.has_key?(arguments, "description")

    assert revise(issue, 1, %{"summary" => " "}, mcpd) == {:error, {:blank, "summary"}}
    assert revise(issue, 1, %{"to" => "OTHER"}, mcpd) == {:error, {:not_editable, "to"}}
    assert revise(issue, 1, %{"body" => "x"}, mcpd) == {:error, {:not_editable, "body"}}

    update = draft!(session, %{"kind" => "jira_update", "to" => "PROJ-1", "summary" => "Old"})
    {:ok, update} = revise(update, 0, %{"description" => "More."}, mcpd)
    assert {_, _, %{"summary" => "Old", "description" => "More."}} = Draft.mcpd_call(update)
    assert revise(update, 1, %{"description" => ""}, mcpd) == {:error, {:blank, "description"}}
    {:ok, update} = revise(update, 1, hd(Draft.versions(update)).fields, mcpd)
    refute Map.has_key?(elem(Draft.mcpd_call(update), 2), "description")
    refute update.payload["edited"]

    move =
      draft!(session, %{
        "kind" => "jira_transition",
        "to" => "PROJ-1",
        "transition" => "Done",
        "comment" => "Shipped."
      })

    {:ok, move} = revise(move, 0, %{"comment" => ""}, mcpd)
    refute Map.has_key?(elem(Draft.mcpd_call(move), 2), "comment")
    assert move.payload["body"] == "Transition to Done"

    comment = draft!(session, %{"kind" => "jira_comment", "to" => "PROJ-1", "body" => "Hi."})
    {:ok, _} = revise(comment, 0, %{"body" => "Hello."}, mcpd)
    assert approve(comment, 1, mcpd) == {:ok, :decided}
    assert [%{"body" => "Hello.", "issue_key" => "PROJ-1"}] = sent(mcpd)
  end

  test "a draft that was decided or goes out by itself takes no change", %{
    session: session,
    mcpd: mcpd
  } do
    hold = draft!(session)
    auto = set!(hold, payload: Map.put(hold.payload, "auto_approved", true))
    assert {:error, {:not_editable, "body"}} = revise(auto, 0, %{"body" => "x"}, mcpd)

    {:ok, _} = Tools.call(ctx(session), "outbox.withdraw", %{"hold" => hold.ref})
    assert revise(hold, 0, %{"body" => "x"}, mcpd) == {:error, {:decided, :withdrawn}}
  end
end
