defmodule OnticWeb.AgentTrafficTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias OnticWeb.{AgentTraffic, ThreadComponents}

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.agent_traffic"

  @leaf %{shape: 6, hue: 2, dup: false}
  @ring %{shape: 8, hue: 1, dup: false}

  defp call(id, name, attrs \\ %{}) do
    Map.merge(
      %{
        call_id: id,
        verb: "Sent to",
        target: name,
        icon: "hero-paper-airplane-micro",
        recipient_id: Ecto.UUID.generate(),
        recipient_mark: @leaf
      },
      attrs
    )
  end

  defp message(name, attrs \\ %{}) do
    sender = %{by: :peer, name: name, session_id: Ecto.UUID.generate(), via: "messages.send"}
    sender = Map.merge(sender, Map.take(attrs, [:instance, :session_id]))

    %{type: :sent, id: "sent-1", at: ~U[2026-12-09 10:00:00Z], text: "Hi", sender: sender}
    |> Map.merge(%{mark: @leaf})
    |> Map.merge(Map.take(attrs, [:mark, :text]))
  end

  defp draw(fun, assigns),
    do: fun |> render_component(assigns) |> LazyHTML.from_fragment()

  defp count(html, selector), do: html |> LazyHTML.query(selector) |> Enum.count()

  test "messages and links to agents' threads are traffic, and an answer of its own is not" do
    run = %{type: :run, head?: false, write_scope: nil, calls: [call("c", "Moss")]}

    for entry <- [
          message("Moss"),
          %{type: :helper},
          run,
          %{type: :remote_run, head?: false, sent: [call("c", "Moss")]},
          %{type: :system, open: "/instances/annex/chat/x", worker: nil, hand_off?: false}
        ],
        do: assert(ThreadComponents.row_kind(entry) == "traffic")

    for entry <- [
          %{run | head?: true},
          %{run | calls: [%{call_id: "c", plumbing?: false}]},
          %{type: :remote_run, head?: true, sent: [call("c", "Moss")]},
          %{type: :remote_run, head?: false, sent: []},
          %{type: :system, open: nil},
          %{type: :system, open: "/x", worker: %{}},
          %{type: :system}
        ],
        do: assert(ThreadComponents.row_kind(entry) == "other")
  end

  test "a mark stands alone only for an agent here that nobody near it looks like" do
    near = fn entries ->
      met = Enum.reduce(entries, %{}, &AgentTraffic.meet(&2, &1))

      for entry <- entries,
          [agent] = AgentTraffic.agents(entry),
          %{shared: shared} = AgentTraffic.share(entry, met),
          do: {AgentTraffic.named?(agent, shared), AgentTraffic.machine?(agent, shared)}
    end

    moss = message("Moss")

    assert near.([moss, moss, message("Birch", %{mark: @ring})]) |> Enum.uniq() == [
             {false, false}
           ]

    assert near.([moss, message("Fern")]) == [{true, false}, {true, false}]

    away = message("Moss", %{mark: :remote, instance: "annex"})
    assert near.([away]) == [{true, false}]
    assert near.([moss, away]) == [{true, false}, {true, true}]
    assert near.([message("Another agent", %{mark: :unknown})]) == [{true, false}]

    assert near.([message("soil-check", %{mark: Ontic.Agents.Icon.inherited(@leaf)})]) == [
             {true, false}
           ]
  end

  test "a message that came in says its start once, and its link stands beside the fold" do
    text = String.duplicate("word ", 100)
    html = draw(&ThreadComponents.entry/1, entry: message("Moss", %{text: text}))

    assert html |> LazyHTML.query("summary") |> LazyHTML.text() |> String.length() < 450
    assert count(html, "summary a") == 0
    assert count(html, "details[data-entry=sent] + a[aria-label='Open thread: Moss'][title]") == 1

    unknown = message("Another agent", %{mark: :unknown, session_id: nil})
    html = draw(&ThreadComponents.entry/1, entry: unknown)
    assert count(html, "a") == 0
    assert count(html, "[data-name=rest]") == 1
  end

  test "only what arrived is a chip, and a receipt says nothing where nobody knows" do
    state = fn kind ->
      %{recipient_state: %{kind: kind, words: "Words"}, recipient_instance: "annex"}
    end

    calls = [
      call("read", "Moss", %{read_at: ~U[2026-12-09 10:00:00Z]}),
      call("unread", "Moss", %{read_at: nil}),
      call("held", "Pip", state.(:held)),
      call("queued", "Pip", state.(:queued)),
      call("denied", "Pip", state.(:denied)),
      call("failed", "Pip", state.(:failed)),
      call("unknown", "Moss")
    ]

    html = draw(&ThreadComponents.sent_lines/1, calls: calls)

    ids =
      html
      |> LazyHTML.query("[id^=sent-]:not([id$=-message], [id$=-diagnose])")
      |> LazyHTML.attribute("id")

    assert ids == Enum.map(calls, &("sent-" <> &1.call_id))

    assert count(html, "[data-chips]") == 2
    for id <- ~w(read unread unknown), do: assert(count(html, "[data-chips] #sent-#{id}") == 1)

    for id <- ~w(held queued denied failed) do
      assert count(html, "[data-chips] #sent-#{id}") == 0
      assert count(html, "#sent-#{id}[data-outbox=#{id}] [data-state=#{id}]") == 1
    end

    assert count(html, "#sent-read [data-read=true]") == 1
    assert count(html, "#sent-unread [data-read=false]") == 1
    assert count(html, "#sent-unknown [data-read]") == 0
    refute html |> LazyHTML.query("#sent-unknown") |> LazyHTML.text() =~ "read"
    assert count(html, "#sent-failed-diagnose") == 1

    # On a linked thread nobody says whose mark it is, so each chip has its name.
    assert count(html, "[data-chips] [data-name=hover]") == 3
    there = %{instance: "annex", slug: "x", reads?: false}
    html = draw(&ThreadComponents.sent_lines/1, calls: calls, there: there)
    assert count(html, "[data-chips] [data-name=rest]") == 3
  end
end
