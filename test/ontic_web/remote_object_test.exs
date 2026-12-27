defmodule OnticWeb.RemoteObjectTest do
  # A peer's waiting row on Home is never a dead card: every kind, with the
  # detail a current peer sends or the bare row an older one sends, offers
  # at least one control that acts or opens.
  use ExUnit.Case, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Ontic.Fleet.Remote
  alias Ontic.UpdaterStub
  alias OnticWeb.ObjectComponents

  @groups %{
    ask: "allow",
    cross_domain: "allow",
    tool_hold: "sign_off",
    field_change: "sign_off",
    draft: "sign_off",
    card: "sign_off",
    report: "thumbs_up",
    digest: "thumbs_up",
    slack: "slack",
    quota: "retry",
    update_approval: "allow",
    update_failed: "retry"
  }

  defp hold(kind, payload),
    do: %{
      "hold" => %{
        "ref" => "h-1",
        "kind" => kind,
        "tool" => "Bash",
        "target" => payload["command"],
        "payload" => payload,
        "inserted_at" => "2026-12-11T09:00:00Z"
      }
    }

  defp place, do: %{"project_slug" => "support-triage", "path" => "lib/case.ex"}

  # What a current peer's snapshot carries for each kind.
  defp detail(:ask), do: hold("ask", %{"command" => "git push", "offers" => ["allow_session"]})
  defp detail(:tool_hold), do: hold("tool", %{"command" => "rm -rf /srv/old"})

  defp detail(:cross_domain),
    do:
      hold("cross_domain", %{
        "sender" => "Env PM",
        "target" => "Case PM",
        "sender_domain" => "personal",
        "target_domain" => "work",
        "text" => "Can you look at the tunnel?"
      })

  defp detail(:field_change),
    do: hold("field_change", %{"field" => "name", "to" => "Case PM", "table" => "agents"})

  defp detail(:draft) do
    %{"hold" => hold} = hold("draft", %{"body" => "The fix ships tonight."})

    %{
      "hold" => Map.put(hold, "target", "Zuri"),
      "signoff" => %{"facts" => [], "approve" => "Approve", "if_approve" => "", "if_deny" => ""}
    }
  end

  defp detail(:card),
    do: %{
      "card" => %{
        "id" => "c1",
        "digest" => "d1",
        "risk" => "low",
        "label" => "Postgres query",
        "body" => %{"text" => "select 1"}
      }
    }

  defp detail(:bw),
    do: %{
      "ref" => "annex-7k2",
      "board" => "annex",
      "link" => "https://github.com/o/annex/issues/7",
      "project_slug" => "annex"
    }

  defp detail(:slack),
    do: %{"link" => "https://slack.com/app_redirect?channel=D0ZURI", "kind" => "dm"}

  defp detail(kind) when kind in [:question, :quota], do: %{"chat_slug" => "triage-pm"}
  defp detail(:agent_changed), do: Map.put(place(), "restore", true)
  defp detail(:handover), do: Map.put(place(), "skip", true)
  defp detail(kind) when kind in [:conflict, :note], do: place()

  defp detail(:update_approval),
    do: updater(UpdaterStub.approval())

  defp detail(:update_failed), do: updater(UpdaterStub.failure())
  defp detail(_kind), do: nil

  defp updater(says),
    do: %{runs: %{commit: "b"}} |> Map.merge(says) |> Jason.encode!() |> Jason.decode!()

  defp row(kind, rich?) do
    item = %{
      "id" => "x-#{kind}",
      "kind" => to_string(kind),
      "group" => Map.get(@groups, kind, "decide"),
      "title" => "A #{kind} from annex",
      "source" => Map.get(%{bw: "bw", slack: "slack", card: "mcpd"}, kind, "ontic"),
      "at" => "2026-12-11T09:00:00Z"
    }

    item =
      if rich?,
        do: Map.merge(item, %{"detail" => detail(kind), "digest" => Remote.digest(detail(kind))}),
        else: item

    capabilities = if rich?, do: %{"home_actions" => true, "mcpd_cards" => true}, else: %{}

    peer = %{
      name: "annex",
      enabled: true,
      status: :online,
      allowed_domains: [:work],
      snapshot: %{"waiting" => [item], "agents" => [], "capabilities" => capabilities}
    }

    [row] = Remote.rows([peer])
    row
  end

  defp render(row),
    do:
      render_component(&ObjectComponents.home_object/1, row: row, now: DateTime.utc_now())
      |> LazyHTML.from_fragment()

  # A control that acts or opens: a button that is not off, or a link.
  defp controls(html) do
    buttons = for b <- LazyHTML.query(html, "button:not([disabled])"), do: b
    links = for a <- LazyHTML.query(html, "a[href]"), do: a
    buttons ++ links
  end

  @tag spec: "ontic.attention.remote_home_actions"
  test "every kind a peer sends offers a control, with its detail or without" do
    for kind <- Remote.kinds(), rich? <- [true, false] do
      html = render(row(kind, rich?))

      shape = "#{kind} (#{if rich?, do: "detail", else: "bare"})"
      assert controls(html) != [], shape <> " is a dead card"

      # A card or draft whose machine's mcpd takes no decision is off and
      # says why instead; anything else still waits on them.
      off? = Enum.any?(LazyHTML.query(html, "button[disabled]"))
      assert off? or LazyHTML.text(html) =~ "Your call", shape <> " reads as handled"
    end
  end

  @tag spec: "ontic.attention.remote_home_actions"
  test "an older peer's rows offer no decision it cannot take, and Restore only where it undoes" do
    bare = render(row(:agent_changed, false))
    assert LazyHTML.query(bare, "[phx-value-decision]") |> Enum.to_list() == []

    rich = render(row(:agent_changed, true))

    assert for(
             b <- LazyHTML.query(rich, "[phx-value-decision]"),
             do: LazyHTML.attribute(b, "phx-value-decision")
           ) == [["restore"], ["settle"]]

    assert LazyHTML.text(LazyHTML.query(rich, "#object-peer-annex--x-agent_changed-settle")) =~
             "Keep the change"

    assert render(row(:handover, false))
           |> LazyHTML.query("[phx-value-decision]")
           |> Enum.empty?()

    assert LazyHTML.text(
             LazyHTML.query(
               render(row(:handover, true)),
               "#object-peer-annex--x-handover-settle[data-intent=tertiary]"
             )
           ) =~ "Skip"

    note = render(row(:note, true))

    assert for(
             b <- LazyHTML.query(note, "[phx-value-decision]"),
             do: LazyHTML.attribute(b, "phx-value-decision")
           ) == [["settle"]]

    assert LazyHTML.text(LazyHTML.query(note, "#object-peer-annex--x-note-settle")) =~ "Got it"
  end
end
