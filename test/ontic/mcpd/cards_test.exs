defmodule Ontic.Mcpd.CardsTest do
  # Deciding mcpd cards from Ontic against the decide goldens: by hold ref
  # for Ontic's cards, by card id for another client's, always with the
  # digest of mcpd's rendering, and a production command only with the
  # short name they typed.
  use ExUnit.Case, async: true

  @moduletag :mcpd

  import ExUnit.CaptureLog

  alias Ontic.Mcpd.{Cards, Client}
  alias Ontic.ScratchMcpd

  @cards ScratchMcpd.golden!("cards_list")["response"]["body"]["cards"]
  @selftest Enum.at(@cards, 0)
  @prod Enum.at(@cards, 2)

  defp decides do
    for {:mcpd, :ontic, %{path: "/ontic/cards/decide", body: body}} <- flush(), do: body
  end

  defp flush do
    receive do
      message -> [message | flush()]
    after
      0 -> []
    end
  end

  @tag spec: "ontic.outbox.decide_with_mcpd_digest"
  @tag spec: "ontic.outbox.scn.other_client_card_by_id"
  @tag spec: "ontic.outbox.high_risk_short_name"
  @tag spec: "ontic.outbox.scn.normal_card_one_tap"
  @tag spec: "ontic.outbox.boot_reconcile_first"
  test "decisions wait for boot reconcile, approve normal Ontic cards in one tap by hold ref, and decide other clients by card id" do
    opts = ScratchMcpd.stub!()

    assert Cards.decide(@selftest, :approve, "ontic-session-1", client: opts, ready?: false) ==
             {:error, :not_ready}

    assert decides() == []

    assert {:ok, %{"ok" => true, "hold" => "h-1", "decision" => "approve"}} =
             Cards.decide(@selftest, :approve, "ontic-session-1", client: opts, ready?: true)

    assert [normal_body] = decides()
    assert normal_body == ScratchMcpd.golden!("decide_approve_by_hold")["request"]["body"]
    refute Map.has_key?(normal_body, "confirm")

    assert {:ok, %{"card" => "ap_cccccccccccccccccccccccccc", "hold" => nil}} =
             Cards.decide(@prod, :reject, "ontic-session-1", client: opts, ready?: true)

    assert [other_body] = decides()
    assert other_body == ScratchMcpd.golden!("decide_reject_by_card")["request"]["body"]
    refute Map.has_key?(other_body, "hold")
  end

  @tag spec: "ontic.outbox.decide_with_mcpd_digest"
  @tag spec: "ontic.outbox.scn.digest_mismatch_sends_nothing"
  test "a digest mcpd no longer holds is refused, and nothing is decided" do
    opts = ScratchMcpd.stub!()
    stale = Map.put(@selftest, "digest", "sha256:" <> String.duplicate("0", 64))

    assert {:error, {:refused, "digest", message}} =
             Cards.decide(stale, :approve, "ontic-session-1", client: opts, ready?: true)

    assert message =~ "changed since Ontic rendered it"
  end

  @tag spec: "ontic.outbox.high_risk_short_name"
  @tag spec: "ontic.outbox.scn.high_risk_needs_name"
  @tag spec: "ontic.outbox.scn.wrong_name_refused"
  test "a high-risk approve requires the short name, refuses wrong names, and sends exact matches" do
    opts = ScratchMcpd.stub!()

    for blank <- [nil, "", "  "] do
      assert Cards.decide(@prod, :approve, "ontic-session-1",
               client: opts,
               ready?: true,
               confirm: blank
             ) ==
               {:error, :short_name}
    end

    assert decides() == []

    assert {:error, {:refused, "short_name", message}} =
             Cards.decide(@prod, :approve, "ontic-session-1",
               client: opts,
               ready?: true,
               confirm: "annex-stg"
             )

    assert message =~ "short name"
    assert decides() == [ScratchMcpd.golden!("decide_short_name_wrong")["request"]["body"]]

    assert {:ok, _} =
             Cards.decide(@prod, :approve, "ontic-session-1",
               client: opts,
               ready?: true,
               confirm: "annex-prod"
             )

    assert [%{"confirm" => "annex-prod", "card" => "ap_cccccccccccccccccccccccccc"}] = decides()
  end

  @tag spec: "ontic.outbox.high_risk_short_name"
  test "a message and a name nobody can type take no typing, and mcpd gets the card's own name" do
    opts = ScratchMcpd.stub!()

    for change <- [
          %{"client" => "ontic", "hold" => "h-1", "mount" => "sql-mcp"},
          %{"mount" => "slack", "tool" => "slack_post_message", "short_name" => "case-triage"},
          %{"mount" => "github", "tool" => "add_issue_comment"},
          %{"short_name" => "1764838800.000100)"},
          %{"short_name" => String.duplicate("a", 31)}
        ] do
      card = Map.merge(@prod, change)
      name = card["short_name"]

      assert Cards.typed_name(card) == nil
      Cards.decide(card, :approve, "ontic-session-1", client: opts, ready?: true)
      assert [%{"decision" => "approve", "confirm" => ^name}] = decides()
    end

    assert Cards.typed_name(Map.put(@prod, "short_name", "db-1.annex")) == "db-1.annex"
  end

  @tag spec: "ontic.outbox.high_risk_short_name"
  test "a GitHub merge, a deletion or an unknown tool of a message mount still takes the typed name" do
    opts = ScratchMcpd.stub!()

    for {mount, tool} <- [
          {"github", "merge_pull_request"},
          {"jira", "jira_delete_comment"},
          {"slack", "slack_run"},
          {"slack", nil}
        ] do
      card = Map.merge(@prod, %{"mount" => mount, "tool" => tool})
      assert Cards.typed_name(card) == "annex-prod"

      assert Cards.decide(card, :approve, "ontic-session-1", client: opts, ready?: true) ==
               {:error, :short_name}
    end

    assert decides() == []
  end

  @tag spec: "ontic.outbox.bearer_never_printed"
  @tag spec: "ontic.outbox.scn.key_never_printed"
  test "a refused bearer fails naming ontic.key, and no log or error holds the key or the bearer" do
    opts = ScratchMcpd.stub!(%{bearer: "not-the-bearer"})
    bearer = Ontic.Mcpd.Keys.derive(ScratchMcpd.key())

    {result, log} =
      with_log([level: :debug], fn ->
        {Client.list_cards(opts),
         Cards.decide(@selftest, :approve, "ontic-session-1", client: opts, ready?: true)}
      end)

    {{:error, {:failing, listed}}, {:error, {:failing, decided}}} = result

    for text <- [listed, decided, log] do
      refute text =~ ScratchMcpd.key()
      refute text =~ bearer
    end

    assert listed =~ "ontic.key"
    assert decided =~ "ontic.key"

    File.rm!(Path.join(opts[:dir], "ontic.key"))
    assert {:error, {:failing, missing}} = Client.list_cards(opts)
    assert missing =~ "ontic.key"
  end
end
