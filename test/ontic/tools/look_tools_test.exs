defmodule Ontic.Tools.LookToolsTest do
  # look.set_tokens commits through Ontic.Look as the calling turn and
  # answers a change card with Undo. Low contrast and crowded hues are
  # warnings on the card, never refusals (friction ruling, 2026-12-04).
  use OnticWeb.ConnCase, async: true

  @moduletag :tools

  import Ontic.ToolsHelpers

  alias Ontic.{Look, Repo}
  alias Ontic.Ledger.Change
  alias Ontic.Look.{Pairs, Seed}

  setup :clean_secrets

  setup do
    seeded = seed!()
    Map.put(seeded, :chief_b, seeded.chief |> session!(turn: 4) |> bearer!())
  end

  defp set(bearer, changes, extra \\ %{}) do
    call_tool(bearer, "look.set_tokens", Map.put(extra, "changes", changes))
  end

  @tag spec: "ontic.look.req.tool_grant"
  @tag spec: "ontic.visibility.agent_text_screened"
  @tag spec: "ontic.tools.mcp_on_agent_endpoint"
  @tag :capture_log
  test "tool grant, grammar and secret screen guard writes, while chief commits and any agent reads tokens",
       ctx do
    extractor = ctx.extractor |> session!() |> bearer!()
    assert {:ok, %{"version" => 1, "tokens" => tokens}} = call_tool(extractor, "look.tokens")
    assert length(tokens) == length(Seed.tokens())

    pm = ctx.pm |> session!() |> bearer!()

    assert {:rpc_error, %{"message" => rpc_msg}} =
             set(pm, [%{"token" => "accent", "light" => "#FF0000"}])

    assert rpc_msg =~ "look.set_tokens"

    assert {:tool_error, bad_msg} =
             set(ctx.chief_b, [%{"token" => "ink-2", "light" => "red; background: url(x)"}])

    assert bad_msg =~ "Nothing changed" and bad_msg =~ "ink-2"

    unfinished_secrets()

    assert {:tool_error, screen_msg} =
             set(ctx.chief_b, [%{"token" => "ink-2", "light" => "#3A3A40"}])

    assert screen_msg == "Nothing changed. The secret check did not finish. Try again."
    assert Look.version() == 1

    clean_secrets(%{})

    assert {:ok, %{"change_card" => %{"version" => 2, "who" => "Chief of staff"}}} =
             set(
               ctx.chief_b,
               [%{"token" => "ink-2", "light" => "#3A3A40", "dark" => nil, "value" => ""}],
               %{"what" => "Softer body text"}
             )

    version = Look.get_version(2)
    chief_id = ctx.chief.id

    assert %Change{actor_kind: :agent, actor_id: ^chief_id, turn_seq: 4} =
             Repo.get!(Change, version.change_id)

    assert version.what == "Softer body text"
  end

  @tag spec: "ontic.look.req.contrast_check"
  test "contrast check warns on low contrast (including rgb/oklch alpha) and passes when clean",
       ctx do
    assert {:ok, %{"change_card" => card}} =
             set(ctx.chief_b, [
               %{"token" => "ink-2", "light" => "rgb(176 176 176)"},
               %{"token" => "graphite", "light" => "rgba(0%, 0%, 0%, 20%)"},
               %{"token" => "turn-ink", "light" => "oklch(80% 0.02 90 / 0.5)"}
             ])

    assert card["version"] == 2
    assert card["undo"] == %{"label" => "Undo", "version" => 2}

    day =
      for %{"theme" => "day", "pair" => pair} = w <- card["warnings"], into: %{}, do: {pair, w}

    assert_in_delta day["ink-2 on canvas"]["ratio"], 2.2, 0.05
    assert day["graphite on canvas"]["ratio"] < 2
    assert day["turn-ink on canvas"]["ratio"] < 2

    assert {:ok, %{"change_card" => %{"version" => 3, "warnings" => []}}} =
             set(ctx.chief_b, [
               %{"token" => "ink-2", "light" => "#3A3A40"},
               %{"token" => "graphite", "light" => "#2B2D30"},
               %{"token" => "turn-ink", "light" => "#1B1D20"}
             ])
  end

  @tag spec: "ontic.look.req.hue_gap_check"
  test "hue-gap check warns on crowded hues and rounds down below the floor", ctx do
    assert {:ok, %{"change_card" => %{"version" => 2, "warnings" => warnings}}} =
             set(ctx.chief_b, [%{"token" => "agent-1", "light" => "oklch(0.47 0.082 212)"}])

    assert %{
             "pair" => "agent-1 and agent-2",
             "theme" => "day",
             "distance" => +0.0,
             "floor" => 0.08
           } = Enum.find(warnings, &(&1["pair"] == "agent-1 and agent-2"))

    values = %{
      "agent-1" => %{value: "oklch(0.7 0.1 30)"},
      "agent-2" => %{value: "oklch(0.7 0.1 76.9)"}
    }

    assert [%{distance: 0.079, message: message}, %{distance: 0.079}] =
             Pairs.check(values, ["agent-2"])

    assert message =~ "0.079 apart"
  end

  @tag spec: "ontic.look.req.seed"
  @tag spec: "ontic.look.req.contrast_check"
  @tag spec: "ontic.look.req.hue_gap_check"
  test "the seed raises no contrast or hue-gap warning in either theme" do
    values = Pairs.values(Seed.tokens())
    assert Pairs.check(values, Map.keys(values)) == []
  end
end
