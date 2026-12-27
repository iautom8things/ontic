defmodule OnticWeb.RemoteObjectTest do
  # A peer's waiting row on Home is never a dead card: every kind, with the
  # detail a current peer sends or the bare row an older one sends, offers
  # a control that acts or opens, or says where to decide it. None opens a
  # page that does not show it.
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

  defp detail(:agent_changed) do
    Map.merge(place(), %{
      "restore" => true,
      "changes" => [%{"label" => "Name", "from" => "Case PM", "to" => "Triage PM"}]
    })
  end

  defp detail(:handover) do
    Map.merge(place(), %{
      "skip" => true,
      "sources" => [
        %{"kind" => "jira", "name" => "Support open", "reason" => "Every ask"},
        %{"kind" => "slack", "name" => "#support", "reason" => "Named in 31 turns"}
      ]
    })
  end

  defp detail(:conflict) do
    side = fn key, value ->
      %{
        "key" => key,
        "value" => value,
        "source" => "Slack",
        "at" => "2026-12-10T09:00:00Z",
        "added" => "2026-12-11T09:00:00Z",
        "review" => "Unreviewed"
      }
    end

    Map.put(place(), "conflict", %{
      "label" => "status",
      "draft" => "Live since Monday. It is late.",
      "sides" => [side.("a", "Live since Monday"), side.("b", "It is late")]
    })
  end

  defp detail(:note), do: place()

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

    detail = if is_map(rich?), do: rich?, else: detail(kind)

    item =
      if rich?,
        do: Map.merge(item, %{"detail" => detail, "digest" => Remote.digest(detail)}),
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

  defp says_where?(html), do: LazyHTML.text(html) =~ ~r/ on annex(\.| is not connected)/

  # A control that acts or opens: a button that is not off, or a link.
  defp controls(html) do
    buttons = for b <- LazyHTML.query(html, "button:not([disabled])"), do: b
    links = for a <- LazyHTML.query(html, "a[href]"), do: a
    buttons ++ links
  end

  @tag spec: "ontic.attention.remote_home_actions"
  test "every kind a peer sends offers a control or says where to decide it, with its detail or without" do
    for kind <- Remote.kinds(), rich? <- [true, false] do
      html = render(row(kind, rich?))

      shape = "#{kind} (#{if rich?, do: "detail", else: "bare"})"
      assert controls(html) != [] or says_where?(html), shape <> " is a dead card"

      # A card or draft whose machine's mcpd takes no decision is off and
      # says why instead; anything else still waits on them.
      off? = Enum.any?(LazyHTML.query(html, "button[disabled]"))
      assert off? or LazyHTML.text(html) =~ ~r/Your call|Conflict/, shape <> " reads as handled"
    end
  end

  @tag spec: "ontic.attention.remote_home_actions"
  test "no row opens a page that does not show it, with or without a thread, a link or a project" do
    thread = %{slug: "triage-pm", name: "Triage PM", path: "/instances/annex/chat/triage-pm"}

    for kind <- Remote.kinds(),
        rich? <- [true, false],
        thread <- [thread, nil],
        without <- [[], [:link], [:project_slug], [:link, :project_slug, :chat_slug]] do
      row = row(kind, rich?)
      data = %{row.data | thread: thread, meta: Map.drop(row.data.meta, without)}
      html = render(%{row | data: data})
      hrefs = for a <- LazyHTML.query(html, "a[href]"), h <- LazyHTML.attribute(a, "href"), do: h
      shape = "#{kind} #{inspect({rich?, thread && :thread, without})}"

      refute Enum.any?(hrefs, &(&1 =~ "/projects/")), shape <> " opens the read-only page"

      if kind not in [:update_approval, :update_failed],
        do:
          refute(Enum.any?(hrefs, &(&1 =~ ~r"^/instances/annex/?$")), shape <> " opens a machine")

      decides? = Enum.any?(LazyHTML.query(html, "button"))
      assert decides? or says_where?(html), shape <> " does not say what to do"
    end
  end

  @tag spec: "ontic.attention.remote_home_actions"
  test "the sources, a conflict and a change stand on the card they are decided on" do
    sources = render(row(:handover, true))
    assert LazyHTML.text(sources) =~ "Support open"
    assert LazyHTML.text(sources) =~ "Named in 31 turns"
    card = "#object-peer-annex--x-handover"
    assert Enum.any?(LazyHTML.query(sources, card <> "-approve"))
    refute Enum.any?(LazyHTML.query(sources, card <> "-open"))

    # One source this build cannot read, and the owner would approve it unseen.
    detail = put_in(detail(:handover), ["sources", Access.at(0)], %{"kind" => "new"})
    unread = render(row(:handover, detail))
    refute Enum.any?(LazyHTML.query(unread, card <> "-approve"))
    assert LazyHTML.text(unread) =~ "on this project's Handover tab on annex."

    conflict = render(row(:conflict, true))
    id = "#object-peer-annex--x-conflict"
    assert LazyHTML.text(LazyHTML.query(conflict, id <> "-side-a")) =~ "Live since Monday"
    assert LazyHTML.text(LazyHTML.query(conflict, id <> "-side-b")) =~ "It is late"

    for part <- ~w(-keep-a -keep-b -keep-both -combine),
        do: assert(Enum.any?(LazyHTML.query(conflict, id <> part)), part)

    change = render(row(:agent_changed, true))
    text = LazyHTML.text(LazyHTML.query(change, "#object-peer-annex--x-agent_changed-changes"))
    assert text =~ "Case PM"
    assert text =~ "Triage PM"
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

    # A machine on an older release sends neither skip nor sources for a step.
    old = row(:handover, place())
    assert old |> render() |> LazyHTML.query("[phx-value-decision]") |> Enum.empty?()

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
