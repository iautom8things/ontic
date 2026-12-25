Code.require_file("../backfill/backfill_helper.exs", __DIR__)
Code.require_file("evals_helper.exs", __DIR__)

defmodule Ontic.Evals.DraftingCheckTest do
  # The drafting check (ontic.evals.drafting_check) on the fake harness and
  # D1's scratch mcpd stub: the Triage PM on Codex gets the owner's request,
  # and that turn's tool calls go over /mcp with the session's own bearer,
  # as the harness would make them. No real mcpd and nothing outbound.
  # async: false -- drives the global Mcpd.Poller singleton
  use Ontic.RuntimeCase

  @moduletag :evals

  import Ontic.EvalsHelper, only: [fact!: 3, serve!: 3]

  alias Ontic.{Agents, Evals, FakeHarness, Repo, ScratchMcpd, ToolsHelpers}
  alias Ontic.Holds.{Draft, Hold, Sender}
  alias Ontic.Mcpd.Poller

  @request "Draft a status note to Zuri about the Salesforce poller"
  @card hd(ScratchMcpd.golden!("cards_list")["response"]["body"]["cards"])

  # A stub mcpd whose card list the test sets through the returned agent.
  defp mcpd!(handlers \\ %{}) do
    listed = start_supervised!({Agent, fn -> [] end})
    cards = fn -> %{"cards" => Agent.get(listed, & &1), "draining" => false} end
    {ScratchMcpd.stub!(Map.put(handlers, :cards, cards)), listed}
  end

  # mcpd lists `cards`, and the poller reads them once.
  defp list!(listed, cards) do
    :ok = Agent.update(listed, fn _ -> cards end)
    :ok = Poller.poll()
  end

  defp start_poller!(client) do
    pid = start_supervised!({Poller, client: client, schedule: fn _ms -> :ok end})
    :ok = ScratchMcpd.allow(pid)
  end

  # The card mcpd renders for a hold, with the `_meta.ontic` block it got.
  defp card(ref, meta), do: %{@card | "hold" => ref, "context" => %{"ontic" => meta}}

  defp bearer(log, session_id) do
    start = Enum.find(FakeHarness.starts(log), &(&1["session"] == session_id))
    start["env"]["ONTIC_MCP_TOKEN"]
  end

  @tag skip: awaits(:search)
  @tag spec: "ontic.evals.drafting_check"
  @tag spec: "ontic.evals.scn.codex_draft_hold"
  @tag spec: "ontic.evals.scn.deny_keeps_check"
  test "the request raises one draft hold whose card lists the fact it cites, and a deny keeps the pass",
       %{seeded: s, log: log} do
    {client, listed} = mcpd!()
    pm = Agents.get("triage-pm")

    {:ok, _} =
      Agents.update(
        :owner,
        pm,
        %{harness: :codex, profile: "work", model: "gpt-5.5-codex"},
        pm.version
      )

    {fact, _} = fact!(s.triage, "Salesforce poller interval is 30 seconds", ["S1"])

    id = start!(Agents.get("triage-pm"), kind: :chat)
    say!(id, "m-1", @request)
    await_status(id, :idle)
    assert Repo.get!(Ontic.Sessions.Session, id).harness == :codex

    # Turn 1's tool calls: a read that serves the fact, then the draft.
    bearer = bearer(log, id)

    assert {:ok, %{"facts" => [_ | _]}} =
             ToolsHelpers.call_tool(bearer, "ontology.search", %{"q" => "poller"})

    assert {:ok, %{"hold" => ref}} =
             ToolsHelpers.call_tool(bearer, "outbox.draft", %{
               "kind" => "slack_message",
               "to" => "D0ZURI",
               "to_label" => "Zuri Yale",
               "body" => "Zuri, the Salesforce poller runs every 30 seconds.",
               "cites" => [fact.ref]
             })

    # Until its card reaches mcpd, the draft lists its facts nowhere.
    assert {:fail, [{:no_card, :none}]} = Evals.drafting_check(id, 1)

    # The card mcpd shows lists the cited fact, and nothing is sent: the
    # call waits on the owner.
    assert {:ok, [_]} =
             Sender.run(DateTime.utc_now(), client: client, ready?: true, draining?: false)

    assert_receive {:mcpd, :waiting, call_pid, %{meta: %{"facts" => facts} = meta}}
    assert facts == [fact.ref]
    assert Repo.get_by!(Hold, ref: ref).status == :pending

    # The check reads what mcpd lists, so it fails until a poll sees the card.
    assert {:fail, [{:no_card, :live}]} = Evals.drafting_check(id, 1)
    start_poller!(client)
    list!(listed, [card(ref, meta)])
    assert {:pass, %Hold{ref: ^ref, kind: :draft}} = Evals.drafting_check(id, 1)

    # They deny it in mcpd's inbox: nothing is sent, the card leaves mcpd's
    # list, and the check still passes.
    done = Process.monitor(call_pid)
    send(call_pid, {:release, ScratchMcpd.result("Rejected by user. Action was NOT executed.")})
    assert_receive {:DOWN, ^done, :process, ^call_pid, _reason}
    assert eventually(fn -> Repo.get_by!(Hold, ref: ref).status == :denied end)
    list!(listed, [])
    assert {:pass, _hold} = Evals.drafting_check(id, 1)
  end

  @tag spec: "ontic.evals.drafting_check"
  @tag spec: "ontic.evals.scn.unsent_card_fails_check"
  test "a draft whose card mcpd never listed, did not take or lists without the fact, or that was withdrawn, fails",
       %{seeded: s} do
    {fact, _} = fact!(s.triage, "Salesforce poller interval is 30 seconds", ["S1"])
    session = ToolsHelpers.session!(s.pm, %{turn: 1})
    serve!(session.id, 1, [fact.ref])
    ctx = ToolsHelpers.ctx(session)

    {:ok, %{hold: ref}} =
      Ontic.Tools.call(ctx, "outbox.draft", %{
        "kind" => "slack_message",
        "to" => "D0ZURI",
        "body" => "Zuri, the poller runs every 30 seconds.",
        "cites" => [fact.ref]
      })

    hold = Repo.get_by!(Hold, ref: ref)
    check = fn -> Evals.drafting_check(session.id, 1) end

    assert {:fail, [{:no_card, :none}]} = check.()

    :ok = Draft.card_state!(hold, :queued, refusal: "cap")
    assert {:fail, [{:no_card, :queued}]} = check.()

    :ok = Draft.card_state!(hold, :gone, error: "unknown mount slack")
    assert {:fail, [{:card_error, "unknown mount slack"}]} = check.()

    # Claimed before its submit reached mcpd, then lost (mcpd's outcome was
    # unknown): mcpd never listed it.
    :ok = Draft.card_state!(hold, :live)
    assert {:fail, [{:no_card, :live}]} = check.()
    :ok = Draft.card_state!(hold, :gone)
    assert {:fail, [{:no_card, :gone}]} = check.()

    # Live again, its card waiting in mcpd. A card that leaves out the cited
    # fact fails; one that lists it passes.
    :ok = Draft.card_state!(hold, :live)
    {client, listed} = mcpd!(%{outcome: &%{"hold" => &1, "state" => "pending"}})
    start_poller!(client)
    meta = Draft.meta(hold)

    list!(listed, [card(ref, %{meta | "facts" => []})])
    assert {:fail, [{:card_missing, [fact_ref]}]} = check.()
    assert fact_ref == fact.ref

    list!(listed, [card(ref, meta)])
    assert {:pass, %Hold{ref: ^ref, card_state: :live}} = check.()

    {:ok, _withdrawn} = Draft.withdraw(ctx, ref)
    assert {:fail, [:withdrawn]} = check.()
  end
end
