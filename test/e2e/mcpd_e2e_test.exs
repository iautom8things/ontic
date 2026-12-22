defmodule Ontic.E2E.McpdE2ETest do
  # A draft from the Triage PM's session to a sent message through a scratch
  # mcpd (make e2e on homebox): the session calls outbox.draft over /mcp,
  # the card mcpd lists carries the hold, the agent and the cites, Ontic
  # decides it by hold key with the digest from the poll, mcpd's selftest
  # write runs, and the hold reads sent with its unreviewed fact confirmed.
  # The scratch daemon runs stage M's release on a free port with its own
  # config and state dirs; nothing here reaches port 7425.
  use OnticWeb.ConnCase, async: false

  import Ontic.ToolsHelpers,
    only: [seed!: 0, session!: 2, bearer!: 1, call_tool: 3, use_secrets: 1, put_env: 2]

  alias Ontic.{Ledger, Repo}
  alias Ontic.Holds.{Hold, Sender}
  alias Ontic.Mcpd.Poller
  alias Ontic.Ontology
  alias Ontic.Ontology.Fact
  alias Ontic.ScratchMcpd

  @moduletag e2e: true
  @moduletag timeout: 300_000

  setup do
    use_secrets(impl: Ontic.ToolsHelpers)
    # Real sockets to the scratch daemon, in place of the Req.Test stub.
    put_env(:req_options, [])
    seeded = seed!()
    scratch = "mcpd-e2e" |> Ontic.TestTmp.dir!() |> ScratchMcpd.new!() |> ScratchMcpd.start!()
    {:ok, seeded: seeded, scratch: scratch}
  end

  defp fact!(seeded, value, review) do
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
      Ledger.transact(:owner, "Review state for the e2e", fn _ ->
        {:ok, fact |> Ecto.Changeset.change(review: review) |> Repo.update!()}
      end)

    fact
  end

  # Polls until mcpd lists the hold's card, at most ~10 polls.
  defp listed!(ref, tries \\ 20) do
    :ok = Poller.poll()

    case Poller.card_for(ref) do
      nil when tries > 0 ->
        receive do
        after
          250 -> listed!(ref, tries - 1)
        end

      nil ->
        hold = Repo.get_by!(Hold, ref: ref)

        flunk(
          "mcpd never listed a card for #{ref}: #{inspect({hold.card_state, hold.payload["card_error"], Poller.cards(), Poller.status()})}"
        )

      card ->
        card
    end
  end

  @tag spec: "ontic.outbox.card_carries_origin"
  @tag spec: "ontic.outbox.scn.card_shows_origin"
  @tag spec: "ontic.outbox.confirmation_by_path"
  @tag spec: "ontic.outbox.decide_with_mcpd_digest"
  @tag spec: "ontic.outbox.scn.ontic_approval_end_to_end"
  test "draft, card with its cites, decide by hold key, sent, fact confirmed", %{
    seeded: seeded,
    scratch: scratch
  } do
    unreviewed = fact!(seeded, "ships Thursday", :unreviewed)
    confirmed = fact!(seeded, "poller fixed", :confirmed)
    session = session!(seeded.pm, %{turn: 1})
    bearer = bearer!(session)

    test = self()

    poller =
      start_supervised!(
        {Poller,
         client: ScratchMcpd.client_opts(scratch), schedule: &send(test, {:scheduled, &1})}
      )

    assert_receive {:scheduled, 0}
    :ok = Poller.poll()
    assert Poller.ready?()
    _ = poller

    assert {:ok, %{"answer" => answer, "hold" => ref}} =
             call_tool(bearer, "outbox.draft", %{
               "kind" => "selftest",
               "to_label" => "mcpd's selftest echo",
               "body" => "Zuri, the poller fix ships Thursday.",
               "cites" => [unreviewed.ref, confirmed.ref]
             })

    assert answer == "Drafted as #{ref}. It waits for Owner's sign-off."

    card = listed!(ref)
    assert card["client"] == "ontic"
    assert card["hold"] == ref

    assert card["context"]["ontic"] == %{
             "item_url" => Ontic.Holds.Draft.item_url(ref),
             "hold" => ref,
             "agent" => "Triage PM",
             "facts" => [unreviewed.ref, confirmed.ref],
             "unconfirmed" => 1
           }

    hold = Repo.get_by!(Hold, ref: ref)
    [{call, _}] = Registry.lookup(Ontic.Holds.Sender.Calls, hold.id)
    watch = Process.monitor(call)

    assert Sender.approve(ref, "ontic-session-e2e") == {:ok, :decided}
    assert_receive {:DOWN, ^watch, :process, ^call, _}, 30_000

    sent = Repo.get!(Hold, hold.id)

    assert {sent.status, sent.decided_via, sent.result} ==
             {:sent, :ontic, "Zuri, the poller fix ships Thursday."}

    assert Repo.get!(Fact, unreviewed.id).review == :confirmed

    assert [line] = Enum.filter(ScratchMcpd.audit(scratch), &(&1["hold"] == ref))

    assert {line["decision"], line["source"], line["ontic_session"], line["outcome"]} ==
             {"approved", "ontic", "ontic-session-e2e", "ok"}

    assert line["digest"] == card["digest"]

    # make e2e ONTIC_E2E_PROOF=<dir> keeps what the run saw, for the stage's proof.
    if dir = System.get_env("ONTIC_E2E_PROOF") do
      File.write!(
        Path.join(dir, "mcpd-e2e-proof.json"),
        Jason.encode!(
          %{
            listed_card: card,
            hold: Map.take(sent, [:ref, :status, :card_state, :decided_via, :result]),
            cited: %{unreviewed.ref => Repo.get!(Fact, unreviewed.id).review},
            audit_line: line
          },
          pretty: true
        )
      )
    end
  end
end
