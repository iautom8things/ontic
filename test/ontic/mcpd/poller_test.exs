defmodule Ontic.Mcpd.PollerTest do
  # Ontic.Mcpd.Poller against the goldens over Req.Test: each poll replaces
  # the card set, an equal poll broadcasts nothing, a failed one keeps the
  # last set, and boot reconcile with mcpd's outcomes comes before any
  # submit or decide. The test drives the clock: the poller's
  # timer is an effect it reports, and poll/1 is one tick.
  # async: false -- starts and drives the named Mcpd.Poller singleton
  use Ontic.DataCase, async: false

  @moduletag :mcpd

  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2, ctx: 1, use_secrets: 1]

  alias Ontic.{Ledger, Pending, Repo, Tools}
  alias Ontic.Holds.{Draft, Hold}
  alias Ontic.Mcpd.Poller
  alias Ontic.Ontology
  alias Ontic.Ontology.Fact
  alias Ontic.ScratchMcpd

  @cards ScratchMcpd.golden!("cards_list")["response"]["body"]["cards"]

  setup do
    use_secrets(impl: Ontic.ToolsHelpers)
    seeded = seed!()
    session = session!(seeded.pm, %{turn: 4})
    {:ok, seeded: seeded, session: session}
  end

  defp start_poller!(client, opts \\ []) do
    test = self()

    schedule = fn delay ->
      ref = make_ref()
      send(test, {:scheduled, delay, ref})
      ref
    end

    pid =
      start_supervised!(
        {Poller, [client: client, schedule: schedule] ++ Keyword.take(opts, [:now])}
      )

    :ok = ScratchMcpd.allow(pid)
    assert_receive {:scheduled, 0, _timer}
    pid
  end

  defp draft!(session, body, cites \\ []) do
    {:ok, %{hold: ref}} =
      Tools.call(ctx(session), "outbox.draft", %{
        "kind" => "slack_reply",
        "to" => "C0CASETRIAGE",
        "thread_ts" => "1764838800.000100",
        "to_label" => "the #support-triage thread",
        "body" => body,
        "cites" => cites
      })

    Repo.get_by!(Hold, ref: ref)
  end

  defp fact!(seeded, value, review) do
    {:ok, zuri} =
      Ontology.create_node(:owner, %{
        kind: :person,
        name: "Zuri #{value}",
        project_id: seeded.triage.id
      })

    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{
        subject_id: zuri.id,
        predicate: "note",
        value: value,
        project_id: seeded.triage.id
      })

    {:ok, {_, fact}} =
      Ledger.transact(:owner, "Set review for the test", fn _ ->
        {:ok, fact |> Ecto.Changeset.change(review: review) |> Repo.update!()}
      end)

    fact
  end

  defp no_cards, do: %{"cards" => [], "draining" => false}

  defp requests do
    receive do
      {:mcpd, kind, request} -> [{kind, request.method, request.path} | requests()]
      {:mcpd_cards, payload} -> [{:broadcast, payload} | requests()]
    after
      0 -> []
    end
  end

  defp sequence(list) do
    {:ok, agent} = Agent.start_link(fn -> list end)

    fn ->
      Agent.get_and_update(agent, fn [next | rest] ->
        {next, if(rest == [], do: [next], else: rest)}
      end)
    end
  end

  @tag spec: "ontic.outbox.draft_revised"
  test "a draft with a card can change only while mcpd lists withdraw" do
    listed = %{"cards" => [], "draining" => false}
    newer = Map.put(listed, "decisions", ["approve", "reject", "withdraw"])
    start_poller!(ScratchMcpd.stub!(%{cards: sequence([newer, listed])}))

    :ok = Poller.poll()
    assert Poller.withdraws?()
    # The next mcpd is an older one.
    :ok = Poller.poll()
    refute Poller.withdraws?()
  end

  describe "full resync" do
    @tag spec: "ontic.outbox.poller_full_resync"
    @tag spec: "ontic.outbox.scn.poll_resync_after_restart"
    @tag spec: "ontic.outbox.scn.same_poll_no_broadcast"
    test "a failed poll keeps the last set, the next replaces it whole, and an equal poll broadcasts nothing" do
      [c1, _c2, c3] = @cards
      first = %{"cards" => [c1, Enum.at(@cards, 2)], "draining" => false}

      only_c3 = %{
        "cards" => [Map.put(c3, "id", "ap_dddddddddddddddddddddddddd")],
        "draining" => false
      }

      client =
        ScratchMcpd.stub!(%{cards: sequence([first, {:transport_error, :econnrefused}, only_c3])})

      :ok = Phoenix.PubSub.subscribe(Ontic.PubSub, "attention")
      start_poller!(client)

      :ok = Poller.poll()
      assert Poller.cards() == first["cards"]
      assert Poller.status() == :ok
      assert_receive {:mcpd_cards, %{cards: cards}}
      assert cards == first["cards"]

      :ok = Poller.poll()
      assert Poller.cards() == first["cards"]
      assert {:failing, why} = Poller.status()
      assert why =~ "could not be reached"
      assert_receive {:mcpd_cards, %{status: {:failing, _}}}

      :ok = Poller.poll()
      assert Poller.cards() == only_c3["cards"]
      assert Poller.status() == :ok

      assert [
               %{
                 "target" => target,
                 "body" => body,
                 "editor" => [],
                 "risk" => "high",
                 "digest" => digest
               }
             ] =
               Poller.cards()

      assert {target, body, digest} == {c3["target"], c3["body"], c3["digest"]}
      expected = only_c3["cards"]
      assert_receive {:mcpd_cards, %{cards: ^expected, status: :ok}}

      # Repeating an identical poll schedules the next tick without rebroadcasting.
      :ok = Poller.poll()
      assert_receive {:scheduled, 5_000, _timer}
      refute_received {:mcpd_cards, _}
    end
  end

  @tag spec: "ontic.outbox.poller_holds_coalescing"
  test "a burst of hold notices runs the queue once after 100 ms" do
    test = self()

    now = fn ->
      send(test, {:queue_check, System.monotonic_time(:millisecond)})
      DateTime.utc_now()
    end

    pid = start_poller!(ScratchMcpd.stub!(%{cards: &no_cards/0}), now: now)
    assert :ok = Poller.poll()
    assert_receive {:queue_check, _checked_at}
    assert_receive {:queue_check, _queue_at}

    started = System.monotonic_time(:millisecond)
    for _ <- 1..8, do: send(pid, {:ledger_changed, %{tables: ["holds"]}})
    assert_receive {:queue_check, at}, 500
    assert at - started >= 99
    refute_receive {:queue_check, _checked_at}, 130
  end

  describe "boot reconcile" do
    @tag spec: "ontic.outbox.boot_reconcile_first"
    @tag spec: "ontic.outbox.scn.boot_settles_sent_write"
    @tag spec: "ontic.outbox.sent_only_on_mcpd_result"
    test "a write mcpd ran before Ontic died is settled first, and nothing is submitted for it",
         %{seeded: seeded, session: session} do
      fact = fact!(seeded, "ships Thursday", :unreviewed)
      hold = draft!(session, "Zuri, the poller fix ships Thursday.", [fact.ref])
      :ok = Draft.card_state!(hold, :live)
      ref = hold.ref

      closed = %{
        ScratchMcpd.golden!("hold_closed")["response"]["body"]
        | "hold" => ref,
          "via" => "mcpd_inbox"
      }

      client = ScratchMcpd.stub!(%{outcome: fn ^ref -> closed end, cards: &no_cards/0})
      :ok = Phoenix.PubSub.subscribe(Ontic.PubSub, "attention")
      start_poller!(client)
      :ok = Poller.poll()

      outcome_path = "/ontic/holds/#{ref}"

      assert [
               {:ontic, "GET", "/ontic/cards"},
               {:ontic, "POST", "/ontic/sessions/reconcile"},
               {:ontic, "GET", ^outcome_path} | rest
             ] = requests()

      refute Enum.any?(rest, &match?({:tools_call, _, _}, &1))
      refute Enum.any?(rest, &match?({:ontic, "POST", _}, &1))

      sent = Repo.get!(Hold, hold.id)

      assert {sent.status, sent.decided_via, sent.result} ==
               {:sent, :mcpd_inbox, "Zuri, the poller fix ships Thursday."}

      assert Repo.get!(Fact, fact.id).review == :confirmed
      assert [%{status: :settled, receipt: receipt}] = items(sent)
      assert receipt =~ "1 cited fact now confirmed"
    end

    @tag spec: "ontic.outbox.boot_reconcile_first"
    @tag spec: "ontic.outbox.scn.boot_withdrawn_waits"
    test "a card mcpd withdrew when Ontic's call ended leaves the hold pending, with no submit",
         %{session: session} do
      hold = draft!(session, "Zuri, the fix is out.")
      :ok = Draft.card_state!(hold, :live)
      ref = hold.ref

      withdrawn = %{
        "hold" => ref,
        "state" => "closed",
        "card" => "ap_eeeeeeeeeeeeeeeeeeeeeeeeee",
        "decision" => "withdrawn",
        "outcome" => "not_run",
        "via" => nil,
        "modified" => false,
        "at" => "2026-12-04T09:01:00Z"
      }

      client = ScratchMcpd.stub!(%{outcome: fn ^ref -> withdrawn end, cards: &no_cards/0})
      start_poller!(client)
      :ok = Poller.poll()
      :ok = Poller.poll()

      assert %Hold{status: :pending, card_state: :withdrawn} = Repo.get!(Hold, hold.id)
      refute Enum.any?(requests(), &match?({:tools_call, _, _}, &1))
    end

    @tag spec: "ontic.outbox.boot_reconcile_first"
    @tag spec: "ontic.outbox.poller_full_resync"
    test "every failed read waits longer, and one that works starts over" do
      no_key = {401, %{"error" => "No key."}}
      failures = [{:transport_error, :econnrefused}, no_key, no_key, no_key, no_key]
      works = %{"cards" => [], "draining" => false}
      client = ScratchMcpd.stub!(%{cards: sequence(failures ++ [works, no_key])})
      poller = start_poller!(client)

      waits =
        for _tick <- 1..7, reduce: [] do
          waits ->
            timer = :sys.get_state(poller).timer
            send(poller, {:timeout, timer, :tick})
            assert_receive {:scheduled, wait, _timer}
            [wait | waits]
        end

      assert Enum.reverse(waits) == [5_000, 10_000, 20_000, 30_000, 30_000, 5_000, 5_000]
    end

    @tag spec: "ontic.outbox.scn.boot_mcpd_unreachable"
    test "while mcpd cannot answer, nothing is submitted or decided", %{session: session} do
      live = draft!(session, "Zuri, the fix is out.")
      :ok = Draft.card_state!(live, :live)
      queued = draft!(session, "Zuri, one more thing.")
      :ok = Draft.card_state!(queued, :queued)

      client =
        ScratchMcpd.stub!(%{
          outcome: fn _ref -> {:transport_error, :econnrefused} end,
          cards: fn -> {:transport_error, :econnrefused} end
        })

      :ok = Phoenix.PubSub.subscribe(Ontic.PubSub, "attention")
      start_poller!(client)

      assert :ok = Poller.poll()
      assert_receive {:mcpd_cards, %{cards: [], status: {:failing, message}, draining: false}}
      assert Poller.status() == {:failing, message}

      for _ <- 1..12, do: :ok = Poller.poll()
      refute_received {:mcpd_cards, _}

      seen = requests()

      assert Enum.all?(seen, fn
               {:ontic, "GET", "/ontic/cards"} -> true
               {:ontic, "GET", "/ontic/holds/" <> _} -> true
               _ -> false
             end)

      refute Poller.ready?()
      assert {:failing, _} = Poller.status()
      assert Repo.get!(Hold, queued.id).card_state == :queued
      assert Repo.get!(Hold, live.id).card_state == :live
    end
  end

  @tag spec: "ontic.outbox.resubmit_only_on_tap"
  @tag spec: "ontic.outbox.scn.expired_card_waits"
  test "an expired card gets no new card from 24 hours of polls and queue runs", %{
    session: session
  } do
    hold = draft!(session, "Zuri, the fix is out.")
    :ok = Draft.card_state!(hold, :expired)
    start = ~U[2026-12-04 19:17:00Z]
    {:ok, clock} = Agent.start_link(fn -> start end)

    client = ScratchMcpd.stub!(%{cards: &no_cards/0})

    start_poller!(client,
      now: fn -> Agent.get_and_update(clock, &{&1, DateTime.add(&1, 3600)}) end
    )

    for _ <- 1..24 do
      :ok = Poller.poll()
      Poller.kick()
    end

    _ = :sys.get_state(Poller)
    refute Enum.any?(requests(), &match?({:tools_call, _, _}, &1))
    assert %Hold{status: :pending, card_state: :expired} = Repo.get!(Hold, hold.id)
  end

  @tag spec: "ontic.outbox.withdraw_ends_draft"
  @tag spec: "ontic.outbox.scn.withdraw_live_draft"
  test "a live draft withdrawn reads withdrawn, its card ends, and Approve sends nothing", %{
    session: session
  } do
    {:ok, %{hold: ref}} =
      Ontic.Tools.call(ctx(session), "outbox.draft", %{
        "kind" => "slack_reply",
        "to" => "C0CASETRIAGE",
        "to_label" => "the #support-triage thread",
        "thread_ts" => "1764838800.000100",
        "body" => "Zuri, the fix is out."
      })

    {:ok, decided} = Agent.start_link(fn -> false end)

    card =
      Map.merge(hd(ScratchMcpd.golden!("cards_list")["response"]["body"]["cards"]), %{
        "hold" => ref
      })

    client =
      ScratchMcpd.stub!(%{
        cards: fn ->
          %{"cards" => if(Agent.get(decided, & &1), do: [], else: [card]), "draining" => false}
        end,
        decide: fn body ->
          Agent.update(decided, fn _ -> true end)
          ScratchMcpd.decide_golden(body)
        end
      })

    start_poller!(client)
    :ok = Poller.poll()
    assert_receive {:mcpd, :waiting, call_pid, _call}
    assert_received {:mcpd, :tools_call, %{name: "slack_post_message"}}
    assert Poller.card_for(ref) == card

    assert {:ok, %{answer: "Withdrew " <> _}} =
             Ontic.Tools.call(ctx(session), "outbox.withdraw", %{"hold" => ref})

    assert_receive {:mcpd, :ontic,
                    %{
                      path: "/ontic/cards/decide",
                      body: %{"hold" => ^ref, "decision" => "reject"}
                    }}

    send(call_pid, {:release, ScratchMcpd.result("Rejected by user. Action was NOT executed.")})

    hold = Repo.get_by!(Hold, ref: ref)
    assert hold.status == :withdrawn
    assert [%{status: :settled}] = items(hold)

    :ok = Poller.poll()
    assert Poller.card_for(ref) == nil

    assert Ontic.Holds.Sender.approve(ref, "ontic-session-1", client: client, ready?: true) ==
             {:error, {:decided, :withdrawn}}

    refute_received {:mcpd, :tools_call, _}
    refute_received {:mcpd, :ontic, %{path: "/ontic/cards/decide"}}
  end

  @tag spec: "ontic.outbox.relay_decides_hold"
  @tag spec: "ontic.outbox.scn.page_answer_ends_relay"
  test "their Deny on the page ends the relay card, and the next poll lists none", %{
    session: session
  } do
    {:ok, {_, hold}} =
      Ontic.Ledger.transact({:system, :gate}, "Held for the test", fn _ ->
        n = Repo.one(from h in Hold, select: coalesce(max(h.n), 0)) + 1

        {:ok,
         Repo.insert!(%Hold{
           n: n,
           ref: Hold.ref(n),
           kind: :tool,
           class: :delete,
           agent_id: session.agent_id,
           session_id: nil,
           project_id: session.project_id,
           tool: "Bash",
           target: "rm -rf /tmp/other",
           payload: %{"command" => "rm -rf /tmp/other"},
           inserted_at: ~U[2026-12-04 07:30:00.000000Z]
         })}
      end)

    ref = hold.ref
    {:ok, decided} = Agent.start_link(fn -> false end)

    card =
      Map.merge(hd(ScratchMcpd.golden!("cards_list")["response"]["body"]["cards"]), %{
        "id" => "ap_c5c5c5c5c5c5c5c5c5c5c5c5c5",
        "hold" => ref,
        "mount" => "relay",
        "tool" => "ask"
      })

    client =
      ScratchMcpd.stub!(%{
        cards: fn ->
          %{"cards" => if(Agent.get(decided, & &1), do: [], else: [card]), "draining" => false}
        end,
        decide: fn body ->
          Agent.update(decided, fn _ -> true end)
          ScratchMcpd.decide_golden(body)
        end
      })

    start_poller!(client)
    :ok = Poller.poll()
    assert_receive {:mcpd, :waiting, pid, %{meta: %{"hold" => ^ref}}}
    assert Poller.card_for(ref) == card

    {:ok, _} = Ontic.Holds.deny(:owner, hold)
    assert %Hold{status: :denied, decided_via: :ontic} = Repo.get!(Hold, hold.id)

    :ok = Poller.poll()
    assert_receive {:mcpd, :ontic, %{path: "/ontic/cards/decide", body: body}}

    assert body == %{
             "hold" => ref,
             "decision" => "reject",
             "digest" => card["digest"],
             "actor" => "ontic"
           }

    mref = Process.monitor(pid)
    send(pid, {:release, ScratchMcpd.result("Denied #{ref}.")})
    assert_receive {:DOWN, ^mref, :process, ^pid, _}

    :ok = Poller.poll()
    assert Poller.card_for(ref) == nil
    assert Repo.get!(Hold, hold.id).status == :denied
  end

  defp items(hold),
    do: Repo.all(from i in Pending.Item, where: fragment("?->>'hold_id' = ?", i.refs, ^hold.id))
end
