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
      {"see <https://example.com/a/>", "see example.com/a"},
      {"in <#C0CASE|support-triage>", "in #support-triage"},
      {"from <@U0ZURI|zuri>", "from @zuri"},
      {"in <#C0BJ5MW8Y3Z|>", "in #C0BJ5MW8Y3Z"},
      {"from <@U0ZURI|> and <@U0BEA>", "from @U0ZURI and @U0BEA"},
      {"ping <!subteam^S012|> and <!subteam^S013>", "ping @S012 and @S013"},
      {"_soft_ ~gone~ `mix test` and *_both_*", "soft gone mix test and both"},
      {"a &amp; b &lt;3 &gt; c", "a & b <3 > c"},
      {"keep snake_case_name and 2*3*4", "keep snake_case_name and 2*3*4"}
    ]

    for {mrkdwn, plain} <- cases, do: assert(SlackText.plain(mrkdwn) == plain, mrkdwn)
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
end
