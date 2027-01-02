defmodule Ontic.Holds.RelayTest do
  # Ontic.Holds.Relay: ask and tool holds relayed to mcpd as relay.ask cards
  # after 2 minutes unanswered on a connected page, or at once with none
  # connected, oldest first within the 4-card limit; the card's answer
  # decides the hold, and a page answer ends the card. now is passed in.
  use Ontic.DataCase, async: true

  @moduletag :holds

  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2, use_secrets: 1]

  alias Ontic.{Ledger, Repo}
  alias Ontic.Holds.{Hold, Relay, Sender}
  alias Ontic.ScratchMcpd

  setup do
    use_secrets(impl: Ontic.ToolsHelpers)
    seeded = seed!()
    session = session!(seeded.pm, %{turn: 2})
    {:ok, seeded: seeded, session: session}
  end

  defp hold!(session, kind, at, attrs \\ %{}) do
    {:ok, {_, hold}} =
      Ledger.transact({:system, :gate}, "Held for the test", fn _ ->
        n = Repo.one(from h in Hold, select: coalesce(max(h.n), 0)) + 1

        fields =
          Map.merge(
            %{
              n: n,
              ref: Hold.ref(n),
              kind: kind,
              class: if(kind == :tool, do: :external_message),
              agent_id: session.agent_id,
              session_id: session.id,
              project_id: session.project_id,
              tool: "Bash",
              target: "gh pr view 2141 --comments",
              digest: if(kind == :tool, do: "sha256:test-#{n}"),
              payload: %{"command" => "gh pr view 2141 --comments"},
              inserted_at: at,
              updated_at: at
            },
            attrs
          )

        {:ok, Repo.insert!(struct!(Hold, fields))}
      end)

    hold
  end

  defp check(now, client, connected?),
    do: Relay.check(now, client: client, ready?: true, draining?: false, connected?: connected?)

  defp asks do
    receive do
      {:mcpd, :tools_call, %{name: "ask"} = call} -> [call | asks()]
      {:mcpd, :tools_call, _other} -> asks()
    after
      0 -> []
    end
  end

  defp waiting(ref) do
    assert_receive {:mcpd, :waiting, pid, %{meta: %{"hold" => ^ref}}}, to_timeout(second: 15)
    pid
  end

  defp release(pid, result) do
    ref = Process.monitor(pid)
    send(pid, {:release, result})
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
  end

  @tag spec: "ontic.outbox.relay_timing"
  @tag spec: "ontic.outbox.scn.relay_after_two_minutes"
  @tag spec: "ontic.outbox.scn.relay_at_once_when_away"
  test "asks wait 2 minutes when a page is connected, while tool holds relay immediately when away",
       %{session: session} do
    ask_hold = hold!(session, :ask, ~U[2026-12-04 09:03:00.000000Z])
    client = ScratchMcpd.stub!()

    assert {:ok, []} = check(~U[2026-12-04 09:04:59.999999Z], client, true)
    assert {:ok, [relayed]} = check(~U[2026-12-04 09:05:00.000000Z], client, true)
    assert relayed.id == ask_hold.id
    waiting(ask_hold.ref)

    assert [%{mount: "relay", arguments: arguments, meta: meta}] = asks()
    assert arguments["title"] == "Triage PM asks to run Bash"
    assert arguments["question"] =~ "gh pr view 2141 --comments"
    assert arguments["question"] =~ "/holds/#{ask_hold.ref}"
    assert meta["hold"] == ask_hold.ref

    tool_hold = hold!(session, :tool, ~U[2026-12-04 09:05:00.000000Z])
    assert {:ok, [relayed_tool]} = check(~U[2026-12-04 09:05:00.000000Z], client, false)
    assert relayed_tool.id == tool_hold.id
    waiting(tool_hold.ref)
    assert [%{arguments: %{"hold" => ref}}] = asks()
    assert ref == tool_hold.ref
  end

  @tag spec: "ontic.outbox.relay_timing"
  test "a card says when a part of the call is hidden", %{session: session} do
    at = ~U[2026-12-04 09:03:00.000000Z]
    cut = "deploy --token [redacted]"
    hidden = hold!(session, :tool, at, %{target: cut, payload: %{"command" => cut}})
    whole = hold!(session, :ask, at)

    line =
      "A part is hidden because it looks like a secret. It still runs. Open the call in the thread to read it."

    assert {"relay", "ask", %{"question" => question}} = Relay.mcpd_call(hidden)
    assert question =~ cut <> "\n\n" <> line
    assert {"relay", "ask", %{"question" => question}} = Relay.mcpd_call(whole)
    refute question =~ "hidden"
  end

  @tag spec: "ontic.outbox.relay_timing"
  @tag spec: "ontic.outbox.scn.no_relay_for_drafts"
  @tag spec: "ontic.outbox.live_card_cap"
  @tag spec: "ontic.outbox.scn.relay_oldest_first"
  test "relay ignores draft/field_change holds and fills remaining cap slots oldest first", %{
    session: session
  } do
    at = ~U[2026-12-04 08:00:00.000000Z]

    hold!(session, :draft, at, %{
      tool: "slack_post_message",
      payload: %{"kind" => "slack_message", "to" => "C0CASETRIAGE", "body" => "Hi."}
    })

    hold!(session, :field_change, at, %{payload: %{"table" => "projects"}})

    for n <- 1..(Sender.cap() - 3) do
      hold!(session, :draft, at, %{card_state: :live, payload: %{"n" => n}})
    end

    [h20, h21, h22] =
      for m <- 0..2,
          do: hold!(session, :ask, DateTime.add(~U[2026-12-04 09:00:00.000000Z], m * 60))

    client = ScratchMcpd.stub!()
    assert {:ok, claimed} = check(~U[2026-12-04 09:10:00.000000Z], client, true)

    assert Enum.map(claimed, & &1.kind) == [:draft, :ask, :ask]
    assert Enum.map(tl(claimed), & &1.id) == [h20.id, h21.id]
    assert Repo.get!(Hold, h22.id).card_state == :none
    assert Sender.live_count() == Sender.cap()
    assert_receive {:mcpd, :tools_call, %{name: "slack_post_message"}}
  end

  @tag spec: "ontic.outbox.relay_decides_hold"
  @tag spec: "ontic.outbox.scn.relay_approved_in_slack"
  @tag spec: "ontic.outbox.scn.relay_expired_still_waits"
  test "Slack DM approval approves the hold once, while an expired relay card stays pending with no second card",
       %{session: session} do
    approved = hold!(session, :tool, ~U[2026-12-04 07:30:00.000000Z], %{session_id: nil})
    ref = approved.ref

    client =
      ScratchMcpd.stub!(%{
        outcome: fn ^ref ->
          %{
            "hold" => ref,
            "state" => "closed",
            "decision" => "approved",
            "outcome" => "ok",
            "via" => "slack",
            "modified" => false
          }
        end
      })

    {:ok, [_]} = check(~U[2026-12-04 07:30:00.000000Z], client, false)
    release(waiting(ref), ScratchMcpd.result("(Approved)\n\nApproved #{ref}."))

    assert %Hold{status: :approved, decided_via: :slack, used_at: nil} =
             Repo.get!(Hold, approved.id)

    expired = hold!(session, :tool, ~U[2026-12-04 07:31:00.000000Z])
    {:ok, [_]} = check(~U[2026-12-04 07:31:00.000000Z], client, false)

    release(
      waiting(expired.ref),
      ScratchMcpd.result("Approval expired after 29 min. Nothing was written.", true)
    )

    assert %Hold{status: :pending, card_state: :expired} = Repo.get!(Hold, expired.id)
    assert {:ok, []} = check(~U[2026-12-04 09:30:00.000000Z], client, false)
    assert length(asks()) == 2
  end
end
