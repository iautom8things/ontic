Code.require_file("../backfill/backfill_helper.exs", __DIR__)

defmodule Ontic.Attention.SlackTextTest do
  # Home's Slack titles read the message as the owner would, never its mrkdwn.
  use Ontic.DataCase, async: true

  @moduletag :attention

  alias Ontic.Attention.{Slack, SlackText}

  doctest SlackText

  @tag spec: "ontic.attention.slack_plain_preview"
  test "tokens read as their words" do
    cases = [
      {"*Today*-<!date^1796965200^{date_long}|2026-12-11>", "Today-2026-12-11"},
      {"<!date^1796965200^{date_short}^https://example.com|Dec 11>", "Dec 11"},
      {"<!here> standup moved", "@here standup moved"},
      {"<!channel|channel> and <!everyone>", "@channel and @everyone"},
      {"ping <!subteam^S012|@oncall>", "ping @oncall"},
      {"see <https://github.com/o/r/pull/9|PR 9>", "see PR 9"},
      {"see <https://example.com/a/>", "see example.com"},
      {"see <https://example.com/a|https://example.com/a>", "see example.com"},
      {"mail <mailto:zuri@example.com>", "mail zuri@example.com"},
      {"see <https://example.com/a|the long pl…", "see the long pl…"},
      {"see <https://example.com/a/very/lo…", "see example.com…"},
      {"see <https://exam…", "see …"},
      {"ping <@U0ZU…", "ping …"},
      {"in <#C0CASE|support-triage>", "in #support-triage"},
      {"from <@U0ZURI|zuri>", "from @zuri"},
      {"in <#C0BJ5MW8Y3Z|>", "in #C0BJ5MW8Y3Z"},
      {"from <@U0ZURI|> and <@U0BEA>", "from someone and someone"},
      {"ping <!subteam^S012|> and <!subteam^S013>", "ping @S012 and @S013"},
      {"_soft_ ~gone~ `mix test` and *_both_*", "soft gone mix test and both"},
      {"a &amp; b &lt;3 &gt; c", "a & b <3 > c"},
      {"keep snake_case_name and 2*3*4", "keep snake_case_name and 2*3*4"}
    ]

    for {mrkdwn, plain} <- cases, do: assert(SlackText.plain(mrkdwn) == plain, mrkdwn)
    assert SlackText.plain("ask <@U0ZURI>", %{"U0ZURI" => "Zuri Yale"}) == "ask @Zuri Yale"
    assert SlackText.plain(nil) == ""
    assert SlackText.plain("") == ""
  end

  @tag spec: "ontic.attention.slack_plain_preview"
  test "a DM's preview is its first line in plain words, cleaned before the cut" do
    Ontic.TestEnv.put(Ontic.Mcpd.Client, impl: Ontic.BackfillHelper.FakeMcpd)

    channel = %{
      "id" => "D0ZURI",
      "kind" => "im",
      "unread_count" => 1,
      "recent" => [
        %{
          "ts" => "1765184500.000100",
          "text" =>
            "*Today*-<!date^1796965200^{date_long}|2026-12-11> <#{String.duplicate("https://example.com/", 9)}|plan> &amp; more\nsecond line"
        }
      ]
    }

    Ontic.TestEnv.put(Ontic.BackfillHelper.FakeMcpd,
      answer: fn "slack_unreads", args ->
        list = if args["channel_types"] == "im,mpim", do: [channel], else: []
        {:ok, Jason.encode!(%{"channels" => list})}
      end
    )

    assert {:ok, [%{preview: "Today-2026-12-11 plan & more"}]} = Slack.read(client: [])
  end

  @tag spec: "ontic.attention.slack_plain_preview"
  test "a direct message from a bot is left out, a bot's mention stays, and a linked person reads by name" do
    zuri = "U0ZURI0001"

    {:ok, node} = Ontic.Ontology.create_node(:owner, %{kind: :person, name: "Zuri Yale"})

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Saw an author", fn _change ->
        account = Ontic.People.observe_slack!(zuri, DateTime.utc_now())
        {:ok, account |> Ecto.Changeset.change(node_id: node.id) |> Ontic.Repo.update!()}
      end)

    says = fn id, kind, message ->
      %{
        "id" => id,
        "kind" => kind,
        "unread_count" => 1,
        "mention_count" => if(kind == "channel", do: 1, else: 0),
        "recent" => [Map.merge(%{"ts" => "1765184500.000100", "text" => "Ping"}, message)]
      }
    end

    dms = [
      says.("D1", "im", %{"user" => "B0BOT00001"}),
      says.("D2", "im", %{"user" => "USLACKBOT"}),
      says.("D3", "im", %{"user" => "U0APP00001", "bot_id" => "B0BOT00002"}),
      says.("D4", "im", %{"user" => zuri, "text" => "Ask <@#{zuri}> or <@U0NOBODY01>"}),
      says.("G1", "mpim", %{"user" => "B0BOT00001"})
    ]

    Ontic.TestEnv.put(Ontic.Mcpd.Client, impl: Ontic.BackfillHelper.FakeMcpd)

    Ontic.TestEnv.put(Ontic.BackfillHelper.FakeMcpd,
      answer: fn "slack_unreads", args ->
        list =
          if args["channel_types"] == "im,mpim",
            do: dms,
            else: [says.("C1", "channel", %{"user" => "B0BOT00001"})]

        {:ok, Jason.encode!(%{"channels" => list})}
      end
    )

    assert {:ok, found} = Slack.read(client: [])
    assert Enum.map(found, & &1.id) == ["D4", "G1", "C1"]
    assert hd(found).preview == "Ask @Zuri Yale or someone"
  end
end
