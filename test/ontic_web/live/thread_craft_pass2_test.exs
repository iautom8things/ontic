defmodule OnticWeb.ThreadCraftPass2Test do
  # Stage UX4c: the second craft pass on the thread. The composer's menus
  # open clear of its card, the dock's fade runs a full line, the Enter hint
  # leaves once the thread holds a message, the switch divider's dots
  # balance, an empty thread names its model and effort as the composer
  # does, a thread with no session yet reads its agent's name without Off,
  # and Home's header agrees with the rail's waiting count. The browser
  # proof covers how they look; these hold what the server sends and app.css.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{FakeHarness, Ledger, Repo, Threads}
  alias Ontic.Pending.Item
  alias OnticWeb.ThreadComponents

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    seeded = Ontic.ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    %{s: seeded}
  end

  defp page(conn, path) do
    {:ok, view, _html} = live(conn, path)

    assert eventually(
             fn -> :sys.get_state(view.pid).socket.assigns[:loading_history] == nil end,
             5_000
           )

    view
  end

  defp doc(html), do: LazyHTML.from_fragment(html)

  defp text(doc, selector),
    do: doc |> LazyHTML.query(selector) |> LazyHTML.text() |> String.replace(~r/\s+/, " ")

  @tag spec: [
         "ontic.web.threads.req.header_presence",
         "ontic.web.threads.req.empty_thread",
         "ontic.web.threads.req.composer_keys_and_draft",
         "ontic.web.threads.req.switch_dividers"
       ]
  test "empty thread header, Enter hint, model switch without orphan divider, Home waiting ring, and switch dot balance",
       %{conn: conn} do
    {:ok, thread} =
      Threads.create_standalone(%{harness: :claude, model: "opus", effort: "high"}, by: :owner)

    view = page(conn, "/chat/" <> thread.id)
    d = view |> render() |> doc()

    refute has_element?(view, "#thread-state")
    assert text(d, "#thread-header h1 + div") |> String.trim() |> String.starts_with?("Claude")
    assert text(d, "#thread-empty-runs") =~ "Claude, Opus, High"
    refute text(d, "#thread-empty-runs") =~ "opus"
    assert has_element?(view, "#composer-hint", "Enter sends, Shift Enter adds a line.")
    refute has_element?(view, "#entries [data-entry=switch-divider]")

    view
    |> element("#composer-model-picker-menu [data-value='claude:personal:sonnet']")
    |> render_click()

    assert has_element?(view, "#thread-empty")
    assert has_element?(view, "#thread-empty-runs", "Sonnet")
    refute has_element?(view, "#entries [data-entry=switch-divider]")

    view
    |> element("#composer")
    |> render_hook("send", %{"text" => "Plan the week", "message_id" => "m-hint"})

    assert eventually(fn -> has_element?(view, "#entries", "Plan the week") end, 5_000)
    refute has_element?(view, "#composer-hint")

    {:ok, _} =
      Ledger.transact({:system, :test}, "Raised a report", fn _change ->
        {:ok, Repo.insert!(%Item{kind: :report, summary: "Review the poller", refs: %{}})}
      end)

    home = page(conn, ~p"/")
    assert eventually(fn -> :sys.get_state(home.pid).socket.assigns.waiting > 0 end, 5_000)
    assert has_element?(home, "#thread-state[data-presence=waiting]", "Waiting on you")
    assert has_element?(home, "#thread-mark[data-presence=waiting] [data-ring=waiting]")

    divider =
      render_component(&ThreadComponents.entry/1,
        entry: %{
          type: :switch,
          harness: :codex,
          model: "gpt-6.2-sol",
          effort: :high,
          at: ~U[2026-12-09 10:26:00.000000Z]
        }
      )
      |> doc()

    words = "[data-entry=switch-divider] > span.text-meta > span"
    dots = divider |> LazyHTML.query(words <> "[aria-hidden=true]") |> Enum.map(&LazyHTML.text/1)
    assert "·" in dots
    refute divider |> LazyHTML.query(words <> ".tabular-nums") |> LazyHTML.text() =~ "·"
  end

  @tag spec: ["ontic.web.threads.req.composer_switch", "ontic.web.threads.req.follow_on_intent"]
  test "composer menus clear the card and dock clearance uses scroll-margin-bottom", %{conn: conn} do
    css = File.read!("assets/css/app.css")

    assert css =~ ~r/\n#composer-card \{\s*position: relative;\s*\}/
    assert css =~ ~r/#composer-card\[data-controls\] \{\s*flex-wrap: wrap;\s*\}/
    assert css =~ ~r/\n#composer-switch > \[data-kind=menu\] \{\s*position: static;\s*\}/

    assert css =~
             ~r/\n#composer-switch \.o-menu \{\s*left: auto;\s*right: auto;\s*inset-inline: auto;\s*bottom: 100%;\s*margin-bottom: var\(--o-sp-2\);\s*width: max-content;\s*min-width: calc\(var\(--o-spacing\) \* 60\);/

    refute css =~ ~r/#main\s*\{[^}]*scroll-padding-bottom/s

    assert css =~
             ~r/#thread-body,\s*#thread-body \*,\s*#turns,\s*#turns \*\s*\{[^}]*scroll-margin-bottom:\s*var\(--o-dock-h,\s*0px\)/s

    view = page(conn, ~p"/chat/triage-pm")
    d = view |> render() |> doc()
    [dock] = d |> LazyHTML.query("#composer-dock") |> LazyHTML.attribute("class")
    assert dock =~ "before:h-8"
    refute dock =~ "before:h-4"
    assert LazyHTML.attribute(LazyHTML.query(d, "#composer-card"), "data-controls") == [""]

    labels =
      d
      |> LazyHTML.query(
        "#composer-model-picker-menu [role=menuitemradio] > span:not([class*='hero-']), #composer-model-picker-menu [role=menuitem] > span:last-child"
      )
      |> LazyHTML.attribute("class")

    assert length(labels) >= 6
    assert Enum.all?(labels, &String.contains?(&1, "whitespace-nowrap"))
  end
end
