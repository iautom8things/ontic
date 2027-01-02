defmodule Ontic.Holds.SenderTest do
  # Ontic.Holds.Sender against the goldens' stub: what each card carries,
  # the 4-card limit and the queue by age, mcpd's refusals as states, a
  # draft sent only on mcpd's result with fact confirmation by where they
  # approved, a deny reaching the drafting session, and a fresh card only on
  # their tap. Each tools/call waits until the test releases it with mcpd's
  # answer.
  use Ontic.DataCase, async: true

  @moduletag :holds

  import ExUnit.CaptureLog
  import Ontic.RuntimeCase, only: [eventually: 1]
  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2, ctx: 1, use_secrets: 1]

  alias Ontic.{Ledger, Pending, Projects, Repo, Tools}
  alias Ontic.Holds.{Draft, Hold, Sender}
  alias Ontic.Ontology
  alias Ontic.Ontology.Fact
  alias Ontic.Runtime.Inbox
  alias Ontic.ScratchMcpd

  @thursday "Zuri, the poller fix ships Thursday."
  @friday "Zuri, the poller fix ships Friday."
  @card hd(ScratchMcpd.golden!("cards_list")["response"]["body"]["cards"])

  setup do
    use_secrets(impl: Ontic.ToolsHelpers)
    seeded = seed!()
    session = session!(seeded.pm, %{turn: 4})
    {:ok, seeded: seeded, session: session}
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

  defp fact!(seeded, value) do
    {:ok, node} =
      Ontology.create_node(:owner, %{
        kind: :person,
        name: "Zuri #{value}",
        project_id: seeded.triage.id
      })

    {:ok, %{fact: fact}} =
      Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "note",
        value: value,
        project_id: seeded.triage.id
      })

    {:ok, {_, fact}} =
      Ledger.transact(:owner, "Unreviewed for the test", fn _ ->
        {:ok, fact |> Ecto.Changeset.change(review: :unreviewed) |> Repo.update!()}
      end)

    fact
  end

  defp set!(hold, fields) do
    {:ok, _} =
      Ledger.transact(:owner, "Set for the test", fn _ ->
        {:ok, Repo.update_all(from(h in Hold, where: h.id == ^hold.id), set: fields)}
      end)

    Repo.get!(Hold, hold.id)
  end

  defp run(client, opts \\ []) do
    {now, opts} = Keyword.pop(opts, :now, DateTime.utc_now())
    Sender.run(now, opts ++ [client: client, ready?: true, draining?: false, connected?: true])
  end

  defp settled do
    me = self()

    for pid <- Task.Supervisor.children(Ontic.Holds.Sender),
        # Read once: the task can end at any time.
        {:dictionary, dict} <- [Process.info(pid, :dictionary)],
        me in Keyword.get(dict, :"$callers", []) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
    end

    forgotten()
  end

  # The registry of calls hears by itself that one ended, maybe after this test does. Until then
  # `Sender.reconcile/1` takes the call as running and leaves its hold alone.
  defp forgotten do
    calls = fn -> Registry.select(Sender.Calls, [{{:_, :"$1", :_}, [], [:"$1"]}]) end
    assert eventually(fn -> Enum.all?(calls.(), &Process.alive?/1) end)
    :ok
  end

  defp waiting(ref) do
    assert_receive {:mcpd, :waiting, pid, %{meta: %{"hold" => ^ref}} = call}
    {pid, call}
  end

  defp release(pid, result) do
    ref = Process.monitor(pid)
    send(pid, {:release, result})
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
    forgotten()
  end

  defp outcome(ref, via, modified \\ false) do
    %{
      "hold" => ref,
      "state" => "closed",
      "card" => "ap_aaaaaaaaaaaaaaaaaaaaaaaaaa",
      "decision" => "approved",
      "outcome" => "ok",
      "via" => via,
      "modified" => modified,
      "at" => "2026-12-04T09:13:00.000000Z"
    }
  end

  defp items(hold),
    do: Repo.all(from i in Pending.Item, where: fragment("?->>'hold_id' = ?", i.refs, ^hold.id))

  defp change_of(table, id) do
    Repo.one(
      from r in "change_rows",
        where: r.table_name == ^table and r.row_id == ^id,
        order_by: [desc: r.at],
        limit: 1,
        select: r.change_id
    )
  end

  describe "what a card carries" do
    @tag spec: "ontic.outbox.card_carries_origin"
    @tag spec: "ontic.outbox.scn.relay_card_calls_relay_ask"
    test "draft and relay cards call mcpd as client ontic with auth headers and _meta.ontic", %{
      seeded: seeded,
      session: session
    } do
      [f1, f2] = [fact!(seeded, "ships Thursday"), fact!(seeded, "poller fixed")]

      {:ok, {_, _}} =
        Ledger.transact(:owner, "Confirmed for the test", fn _ ->
          {:ok, f2 |> Ecto.Changeset.change(review: :confirmed) |> Repo.update!()}
        end)

      draft_hold = draft!(session, @thursday, [f1.ref, f2.ref])
      relay_hold = tool_hold!(session, "gh pr view 2141 --comments")
      client = ScratchMcpd.stub!()
      golden = ScratchMcpd.golden!("relay_ask")

      {:ok, [_, _]} = run(client, connected?: false)
      {_pid, draft_call} = waiting(draft_hold.ref)
      {_pid, relay_call} = waiting(relay_hold.ref)

      assert {draft_call.mount, draft_call.name} == {"slack", "slack_post_message"}

      assert draft_call.arguments == %{
               "channel_id" => "C0CASETRIAGE",
               "thread_ts" => "1764838800.000100",
               "text" => @thursday
             }

      assert draft_call.headers["x-mcpd-client"] == "ontic"
      assert {:ok, auth} = Ontic.Mcpd.Keys.beam_auth(client)
      assert draft_call.headers["x-mcpd-ontic-auth"] == auth
      refute Map.has_key?(draft_call.headers, "x-mcpd-client-pid")

      assert draft_call.meta == %{
               "hold" => draft_hold.ref,
               "item_url" => Draft.item_url(draft_hold.ref),
               "agent" => "Triage PM",
               "facts" => [f1.ref, f2.ref],
               "unconfirmed" => 1
             }

      assert {relay_call.mount, relay_call.name} == {golden["mount"], golden["tool"]}
      assert relay_call.headers["x-mcpd-client"] == golden["headers"]["x-mcpd-client"]
      assert relay_call.arguments["hold"] == relay_hold.ref
      assert relay_call.arguments["title"] == golden["arguments"]["title"]
      assert relay_call.arguments["question"] =~ "gh pr view 2141 --comments"
      assert relay_call.arguments["question"] =~ Draft.item_url(relay_hold.ref)

      assert Map.keys(relay_call.meta) |> Enum.sort() ==
               golden["_meta"]["ontic"] |> Map.keys() |> Enum.sort()

      assert %{"hold" => ref, "agent" => "Triage PM", "facts" => []} = relay_call.meta
      assert ref == relay_hold.ref
    end
  end

  @tag spec: "ontic.outbox.jira_profile_work_only"
  @tag spec: "ontic.outbox.scn.profile_follows_domain"
  test "only a work-domain project's draft names the ontic-work profile", %{
    seeded: seeded,
    session: session
  } do
    personal = Ontic.ToolsHelpers.env_project!()

    work = draft!(session, @thursday)
    home = session!(seeded.pm, %{project_id: personal.id}) |> draft!("A note to self.")
    client = ScratchMcpd.stub!()

    {:ok, [_, _]} = run(client)
    {_, work_call} = waiting(work.ref)
    {_, home_call} = waiting(home.ref)

    assert work_call.headers["x-mcpd-profile"] == "ontic-work"
    refute Map.has_key?(home_call.headers, "x-mcpd-profile")
  end

  @tag spec: "ontic.outbox.live_card_cap"
  @tag spec: "ontic.outbox.scn.fifth_and_sixth_queue"
  @tag spec: "ontic.outbox.scn.slot_goes_to_oldest"
  test "up to Sender.cap() go live, the rest queue by age, and a freed slot goes to the oldest",
       %{session: session} do
    cap = Sender.cap()

    holds =
      for i <- 0..(cap + 1) do
        session
        |> draft!("Draft #{i + 1}.")
        |> set!(inserted_at: DateTime.add(~U[2026-12-04 09:00:00.000000Z], i * 60))
      end

    client = ScratchMcpd.stub!()
    {:ok, claimed} = run(client)
    assert Enum.map(claimed, & &1.id) == holds |> Enum.take(cap) |> Enum.map(& &1.id)

    calls = for hold <- Enum.take(holds, cap), into: %{}, do: {hold.ref, waiting(hold.ref)}
    refute_receive {:mcpd, :waiting, _, _}, 100

    assert Enum.map(holds, &Repo.get!(Hold, &1.id).card_state) ==
             List.duplicate(:live, cap) ++ [:queued, :queued]

    h2 = Enum.at(holds, 1)
    h_first_queued = Enum.at(holds, cap)
    h_second_queued = Enum.at(holds, cap + 1)
    {pid, _call} = calls[h2.ref]

    release(
      pid,
      ScratchMcpd.result("Approval expired after 29 min. Nothing was written.", true)
    )

    assert %Hold{status: :pending, card_state: :expired} = Repo.get!(Hold, h2.id)

    {:ok, [next]} = run(client)
    assert next.id == h_first_queued.id
    waiting(h_first_queued.ref)
    assert Repo.get!(Hold, h_second_queued.id).card_state == :queued
  end

  @tag spec: "ontic.outbox.refusals_mapped"
  @tag spec: "ontic.outbox.scn.three_refusals"
  @tag spec: "ontic.outbox.scn.drain_retried"
  test "drain, cap and duplicate leave holds pending with distinct notices and drained holds retry",
       %{session: session} do
    [h1, h2, h3] = for body <- ~w(One Two Three), do: draft!(session, body <> ".")

    texts = %{
      h1.ref => "mcpd is restarting for an upgrade. Nothing was written. Retry in a minute.",
      h2.ref =>
        "Not submitted: this session already has 5 cards waiting for approval (ap_x). Wait for a decision first.",
      h3.ref =>
        "Not submitted: an identical request is already waiting (card ap_y). Wait for that decision."
    }

    client =
      ScratchMcpd.stub!(%{
        tools_call: fn call -> ScratchMcpd.result(texts[call.meta["hold"]], true) end
      })

    {:ok, [_, _, _]} = run(client)
    :ok = settled()

    [r1, r2, r3] = Enum.map([h1, h2, h3], &Repo.get!(Hold, &1.id))
    assert Enum.map([r1, r2, r3], & &1.status) == [:pending, :pending, :pending]
    assert Enum.map([r1, r2, r3], & &1.payload["refusal"]) == ["drain", "cap", "duplicate"]
    assert {r1.card_state, r2.card_state} == {:queued, :queued}
    refute r3.card_state == :live

    lines = Enum.map([r1, r2, r3], &Draft.notices/1)
    assert lines |> List.flatten() |> Enum.uniq() |> length() == 3

    # Once mcpd accepts submits again, queued (non-duplicate) holds retry.
    set!(r2, card_state: :live)
    retry_client = ScratchMcpd.stub!()
    {:ok, [claimed]} = run(retry_client)
    assert claimed.id == r1.id
    waiting(r1.ref)
    assert Repo.get!(Hold, r1.id).card_state == :live
  end

  describe "sent only on mcpd's result" do
    setup %{seeded: seeded, session: session} do
      facts = [fact!(seeded, "ships Thursday"), fact!(seeded, "poller fixed")]
      hold = draft!(session, @thursday, Enum.map(facts, & &1.ref))
      {:ok, facts: facts, hold: hold}
    end

    @tag spec: "ontic.outbox.sent_only_on_mcpd_result"
    @tag spec: "ontic.outbox.scn.approved_in_ontic_not_yet_sent"
    @tag spec: "ontic.outbox.scn.write_failed"
    test "Ontic Approve waits for mcpd's result, and a failed write fails the hold confirming nothing",
         %{hold: hold, facts: facts} do
      {client, pid} = live!(hold, outcome(hold.ref, "ontic"))
      card = Map.put(@card, "hold", hold.ref)

      assert Sender.approve(hold.ref, "ontic-session-1", client: client, ready?: true, card: card) ==
               {:ok, :decided}

      assert_receive {:mcpd, :ontic,
                      %{
                        path: "/ontic/cards/decide",
                        body: %{"hold" => _, "decision" => "approve"}
                      }}

      assert Repo.get!(Hold, hold.id).status == :pending
      assert [%{status: :open}] = items(hold)

      release(pid, ScratchMcpd.result("(Approved but failed)\n\nchannel_not_found", true))

      assert %Hold{status: :failed, result: result} = Repo.get!(Hold, hold.id)
      assert result == "You approved it, but mcpd could not send it: channel_not_found."
      assert reviews(facts) == [:unreviewed, :unreviewed]
    end

    @tag spec: "ontic.outbox.sent_only_on_mcpd_result"
    @tag spec: "ontic.outbox.confirmation_by_path"
    @tag spec: "ontic.outbox.scn.inbox_approval_confirms"
    test "unchanged inbox approval confirms cited facts in one change while leaving cited agreements unreviewed",
         %{seeded: seeded, session: session, hold: hold, facts: facts} do
      {_client, pid} = live!(hold, outcome(hold.ref, "mcpd_inbox"))
      release(pid, ScratchMcpd.result("(Approved)\n\n{\"ok\":true,\"ts\":\"1764839580.000200\"}"))

      sent = Repo.get!(Hold, hold.id)
      assert {sent.status, sent.decided_via, sent.result} == {:sent, :mcpd_inbox, @thursday}
      assert reviews(facts) == [:confirmed, :confirmed]
      assert [%{status: :settled, receipt: receipt} = item] = items(hold)

      assert receipt ==
               "Sent at 9:13\u00A0AM to the #support-triage thread (C0CASETRIAGE). 2 cited facts now confirmed."

      change = change_of("holds", hold.id)
      assert change_of("pending_items", item.id) == change
      assert Enum.map(facts, &change_of("facts", &1.id)) == [change, change]

      {:ok, %{fact: choice}} =
        Ontology.capture_agreement(ctx(session).actor, seeded.triage, "Storage", "SQLite", %{
          "role" => "provisional"
        })

      agree_hold = draft!(session, "Using SQLite.") |> set!(cites: [choice.id])
      {_client, pid2} = live!(agree_hold, outcome(agree_hold.ref, "mcpd_inbox"))

      release(
        pid2,
        ScratchMcpd.result("(Approved)\n\n{\"ok\":true,\"ts\":\"1764839580.000201\"}")
      )

      assert Repo.reload!(agree_hold).status == :sent
      assert Repo.reload!(choice).review == :unreviewed
      assert hd(items(agree_hold)).receipt =~ "leaves agreements unchanged"
    end

    @tag spec: "ontic.outbox.confirmation_by_path"
    @tag spec: "ontic.outbox.scn.slack_dm_leaves_unreviewed"
    @tag spec: "ontic.outbox.scn.edited_draft_leaves_unreviewed"
    test "Slack DM and edited inbox approvals send without confirming cited facts", %{
      session: session,
      hold: hold,
      facts: facts
    } do
      {_client, pid} = live!(hold, outcome(hold.ref, "slack"))
      release(pid, ScratchMcpd.result("(Approved)\n\nposted"))

      assert %Hold{status: :sent, decided_via: :slack, result: @thursday} =
               Repo.get!(Hold, hold.id)

      assert reviews(facts) == [:unreviewed, :unreviewed]
      assert [%{receipt: receipt}] = items(hold)
      assert receipt =~ "the 2 cited facts stay unreviewed"

      edited_hold = draft!(session, @thursday, Enum.map(facts, & &1.ref))
      {_client, pid2} = live!(edited_hold, outcome(edited_hold.ref, "mcpd_inbox", true))

      release(
        pid2,
        ScratchMcpd.result(
          "(Approved)\n\nThe user edited this proposal in the mcpd inbox before approval. " <>
            "These approved values were passed to the action:\n" <>
            Jason.encode!(%{"text" => @friday}, pretty: true) <> "\n\nposted"
        )
      )

      assert %Hold{status: :sent, decided_via: :mcpd_inbox, result: @friday} =
               Repo.get!(Hold, edited_hold.id)

      assert reviews(facts) == [:unreviewed, :unreviewed]
      assert [%{receipt: edit_receipt}] = items(edited_hold)
      assert edit_receipt =~ "stay unreviewed"
    end

    @tag spec: "ontic.outbox.sent_only_on_mcpd_result"
    @tag spec: "ontic.outbox.resubmit_only_on_tap"
    test "a call that broke after it went out settles from mcpd's outcome, so Approve sends it no second time",
         %{hold: hold} do
      ref = hold.ref

      client =
        ScratchMcpd.stub!(%{
          tools_call: fn _call -> {:transport_error, :closed} end,
          outcome: fn ^ref -> {:transport_error, :econnrefused} end
        })

      {:ok, [_]} = run(client)
      :ok = settled()
      assert %Hold{status: :pending, card_state: :live} = Repo.get!(Hold, hold.id)

      client = ScratchMcpd.stub!(%{outcome: fn ^ref -> outcome(ref, "slack") end})
      assert Sender.reconcile(client: client) == :ok
      assert %Hold{status: :sent, decided_via: :slack} = Repo.get!(Hold, hold.id)

      assert Sender.approve(ref, "ontic-session-1", client: client, ready?: true) ==
               {:error, {:decided, :sent}}

      assert length(for {:mcpd, :tools_call, _} <- flush(), do: 1) == 1
    end
  end

  describe "a deny" do
    @tag spec: "ontic.outbox.deny_reaches_agent"
    @tag spec: "ontic.outbox.scn.deny_in_slack"
    @tag spec: "ontic.outbox.decide_with_mcpd_digest"
    @tag spec: "ontic.outbox.sent_only_on_mcpd_result"
    test "denials from Slack DM or Ontic reject with digest and notify the session, while not-found reconciles sent outcome",
         %{seeded: seeded, session: session} do
      # 1. Slack DM deny
      fact = fact!(seeded, "release notes")
      slack_hold = draft!(session, @thursday, [fact.ref])
      sref = slack_hold.ref
      rejected = %{outcome(sref, "slack") | "decision" => "rejected", "outcome" => "not_run"}
      client = ScratchMcpd.stub!(%{outcome: fn ^sref -> rejected end})
      {:ok, [_]} = run(client)
      {pid, _} = waiting(sref)
      release(pid, ScratchMcpd.result("Rejected by user. Action was NOT executed."))

      assert %Hold{status: :denied, decided_via: :slack} = Repo.get!(Hold, slack_hold.id)
      assert [%{status: :settled}] = items(slack_hold)
      assert Repo.get!(Fact, fact.id).review == :unreviewed

      # 2. Ontic Deny with digest and note
      ontic_hold = draft!(session, @thursday)
      ontic_client = ScratchMcpd.stub!()
      {:ok, [_]} = run(ontic_client)
      waiting(ontic_hold.ref)
      card = Map.put(@card, "hold", ontic_hold.ref)

      assert {:ok, %Hold{status: :denied, decided_via: :ontic}} =
               Sender.deny(ontic_hold.ref, "ontic-session-1", "Wait for the release notes.",
                 client: ontic_client,
                 ready?: true,
                 card: card
               )

      assert_receive {:mcpd, :ontic, %{path: "/ontic/cards/decide", body: body}}

      assert body == %{
               "hold" => ontic_hold.ref,
               "decision" => "reject",
               "digest" => card["digest"],
               "actor" => "ontic-session-1"
             }

      # 3. Deny when mcpd returns not_found reconciles against outcome (already sent)
      sent_hold = draft!(session, @friday)
      sent_ref = sent_hold.ref
      not_found = ScratchMcpd.golden!("decide_not_found")["response"]

      nf_client =
        ScratchMcpd.stub!(%{
          decide: fn _body -> {not_found["status"], not_found["body"]} end,
          outcome: fn ^sent_ref -> outcome(sent_ref, "slack") end
        })

      {:ok, [_]} = run(nf_client)
      waiting(sent_ref)
      sent_card = Map.put(@card, "hold", sent_ref)

      assert Sender.deny(sent_ref, "ontic-session-1", "Do not send.",
               client: nf_client,
               ready?: true,
               card: sent_card
             ) == {:error, {:decided, :sent}}

      assert %Hold{status: :sent, decided_via: :slack} = Repo.get!(Hold, sent_hold.id)

      assert Enum.map(Inbox.waiting(session.id), & &1.text) == [
               "[Ontic: draft decision]\n\n#{sref} denied.",
               "[Ontic: draft decision]\n\n#{ontic_hold.ref} denied: Wait for the release notes.",
               "[Ontic: draft decision]\n\n#{sent_ref} sent."
             ]
    end
  end

  describe "a deny while mcpd does not answer" do
    @describetag spec: "ontic.outbox.deny_reaches_agent"

    defp gone(ref), do: %{decide: fn _ -> closed() end, outcome: fn ^ref -> closed() end}
    defp closed, do: {:transport_error, :econnrefused}

    defp denied_alone!(session) do
      hold = session |> draft!(@thursday) |> set!(card_state: :live)
      card = Map.put(@card, "hold", hold.ref)
      away = [client: ScratchMcpd.stub!(gone(hold.ref)), ready?: true, card: card]

      assert {:ok, %Hold{status: :denied, decided_via: :ontic, card_state: :live}} =
               Sender.deny(hold.ref, "ontic-session-1", nil, away)

      assert [%{status: :settled, receipt: receipt}] = items(hold)
      assert receipt == "Denied in Ontic. mcpd closes its card once it is back."
      assert texts(session) == ["[Ontic: draft decision]\n\n#{hold.ref} denied."]
      flush()
      {hold, card}
    end

    defp texts(session), do: Enum.map(Inbox.waiting(session.id), & &1.text)

    test "counts at once, and mcpd's card is closed when it is back", %{session: session} do
      {hold, card} = denied_alone!(session)
      ref = hold.ref

      {:ok, state} = Agent.start_link(fn -> %{"hold" => ref, "state" => "pending"} end)
      back = [client: ScratchMcpd.stub!(%{outcome: fn ^ref -> Agent.get(state, & &1) end})]

      assert :ok = Sender.reconcile(back)
      assert Repo.get!(Hold, hold.id).card_state == :live
      assert :ok = Sender.end_cards([card], back ++ [ready?: true])
      assert_received {:mcpd, :ontic, %{path: "/ontic/cards/decide", body: body}}
      assert %{"hold" => ^ref, "decision" => "reject"} = body

      rejected = %{outcome(ref, "ontic") | "decision" => "rejected", "outcome" => "not_run"}
      Agent.update(state, fn _ -> rejected end)
      assert :ok = Sender.reconcile(back)
      assert %Hold{status: :denied, card_state: :gone} = Repo.get!(Hold, hold.id)
      assert length(texts(session)) == 1
    end

    test "before mcpd ever answered needs no card either", %{session: session} do
      hold = session |> draft!(@thursday) |> set!(card_state: :live)

      assert {:ok, %Hold{status: :denied}} =
               Sender.deny(hold.ref, "ontic-session-1", nil, card: nil)
    end

    test "says so when the message had already gone out", %{session: session} do
      {hold, _card} = denied_alone!(session)
      ref = hold.ref
      back = ScratchMcpd.stub!(%{outcome: fn ^ref -> outcome(ref, "slack") end})

      assert :ok = Sender.reconcile(client: back)

      assert %Hold{status: :sent, decided_via: :slack, card_state: :gone} =
               Repo.get!(Hold, hold.id)

      assert List.last(texts(session)) =~ "#{ref} was sent after all"
    end
  end

  @tag spec: "ontic.outbox.resubmit_only_on_tap"
  @tag spec: "ontic.outbox.scn.tap_resubmits_and_decides"
  @tag spec: "ontic.outbox.decide_with_mcpd_digest"
  test "their Approve on an expired draft submits one fresh card and decides it with the digest they saw",
       %{session: session} do
    digest = "sha256:" <> String.duplicate("cc33", 16)
    hold = session |> draft!(@thursday) |> set!(card_state: :expired, digest: digest)
    ref = hold.ref
    client = ScratchMcpd.stub!(%{outcome: fn ^ref -> outcome(ref, "ontic") end})

    assert Sender.approve(ref, "ontic-session-1", client: client, ready?: true) == {:ok, :decided}
    {pid, _call} = waiting(ref)
    assert_received {:mcpd, :ontic, %{path: "/ontic/cards/decide", body: body}}

    assert body == %{
             "hold" => ref,
             "decision" => "approve",
             "digest" => digest,
             "actor" => "ontic-session-1"
           }

    release(pid, ScratchMcpd.result("(Approved)\n\nposted"))
    assert %Hold{status: :sent, decided_via: :ontic} = Repo.get!(Hold, hold.id)
    assert length(for {:mcpd, :tools_call, _} <- flush(), do: 1) == 1
  end

  @tag spec: "ontic.outbox.high_risk_short_name"
  @tag spec: "ontic.outbox.withdraw_ends_draft"
  @tag spec: "ontic.outbox.resubmit_only_on_tap"
  test "an expired high-risk draft sends its name with one tap, concurrent taps submit once, and withdraw blocks approve",
       %{session: session} do
    digest = "sha256:" <> String.duplicate("cc33", 16)

    high_risk = draft!(session, @thursday)

    high_risk =
      set!(high_risk,
        card_state: :expired,
        digest: digest,
        payload:
          Map.merge(high_risk.payload, %{
            "card_risk" => "high",
            "card_short_name" => "1764838800.000100)"
          })
      )

    client = ScratchMcpd.stub!()

    # One an older Ontic kept without its name has nothing to decide with yet.
    assert Sender.rendering(%{high_risk | payload: %{"card_risk" => "high"}}) == nil

    assert Sender.approve(high_risk.ref, "ontic-session-1", client: client, ready?: true) ==
             {:ok, :decided}

    waiting(high_risk.ref)
    assert_received {:mcpd, :ontic, %{path: "/ontic/cards/decide", body: body}}
    assert {body["digest"], body["confirm"]} == {digest, "1764838800.000100)"}
    flush()

    raced = session |> draft!("Concurrent.") |> set!(card_state: :expired, digest: digest)

    log =
      capture_log(fn ->
        results =
          1..4
          |> Enum.map(fn _ ->
            Task.async(fn ->
              Sender.approve(raced.ref, "ontic-session-1", client: client, ready?: true)
            end)
          end)
          |> Task.await_many()

        assert Enum.all?(results, &(&1 in [{:ok, :decided}, {:error, :live}]))
        waiting(raced.ref)
        refute_receive {:mcpd, :waiting, _, _}, 100
      end)

    refute log =~ "already_registered"
    assert length(for {:mcpd, :tools_call, _} <- flush(), do: 1) == 1

    other = session |> draft!("Another one.") |> set!(card_state: :expired, digest: digest)
    {:ok, _} = Tools.call(ctx(session), "outbox.withdraw", %{"hold" => other.ref})

    assert Sender.approve(other.ref, "ontic-session-1", client: client, ready?: true) ==
             {:error, {:decided, :withdrawn}}

    assert %Hold{status: :withdrawn, card_state: :expired} = Repo.get!(Hold, other.id)
    assert flush() == []
  end

  defp live!(hold, outcome) do
    ref = hold.ref
    client = ScratchMcpd.stub!(%{outcome: fn ^ref -> outcome end})
    {:ok, [_]} = run(client)
    {pid, _call} = waiting(ref)
    {client, pid}
  end

  defp reviews(facts), do: Enum.map(facts, &Repo.get!(Fact, &1.id).review)

  defp flush do
    receive do
      message -> [message | flush()]
    after
      0 -> []
    end
  end

  defp tool_hold!(session, command) do
    {:ok, {_, hold}} =
      Ledger.transact({:system, :gate}, "Held for the test", fn _ ->
        n = Repo.one(from h in Hold, select: coalesce(max(h.n), 0)) + 1

        {:ok,
         Repo.insert!(%Hold{
           n: n,
           ref: Hold.ref(n),
           kind: :tool,
           class: :external_message,
           agent_id: session.agent_id,
           session_id: session.id,
           project_id: session.project_id,
           tool: "Bash",
           target: command,
           digest: "sha256:test",
           payload: %{"command" => command}
         })}
      end)

    hold
  end
end
