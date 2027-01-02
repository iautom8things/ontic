defmodule OnticWeb.CompactionsTest do
  # The compactions of a thread: the chip in the workbench, the list in Logs under Context, and
  # the summary in its place, here and for a linked machine.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.compactions"

  import Phoenix.LiveViewTest

  alias Ontic.CompactionStores, as: Stores
  alias Ontic.{Repo, ToolsHelpers}
  alias Ontic.Sessions.{Compactions, Session}
  alias OnticWeb.Components.Compactions, as: View
  alias OnticWeb.Peer.ThreadTabsController
  alias OnticWeb.ThreadLive.{Remote, RemoteHealth, RemoteTabs, Thread}

  setup :register_and_log_in_owner

  @now ~U[2027-01-02 12:00:00Z]
  @at ~U[2027-01-02 08:00:00.000000Z]
  @path "/chat/triage-pm"

  setup do
    ToolsHelpers.clean_secrets(%{})
    %{s: ToolsHelpers.seed!(), home: Ontic.TestTmp.dir!("compactions-page")}
  end

  defp grok!(c, attrs \\ %{}) do
    pointer = Stores.grok!(c.home, "g-1", [{0, :auto}, {600, :manual}], @at)
    fill = %{"used" => 34_118, "window" => 200_000, "at" => "2027-01-02T08:11:00Z"}
    own = %{harness: :grok, pointer: pointer, harness_session_id: "g-1", status: :ended}

    ToolsHelpers.session!(
      c.s.pm,
      own |> Map.merge(%{started_at: @at, fill: fill}) |> Map.merge(attrs)
    )
  end

  defp stored(id, more \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "at" => "2027-01-02T08:00:00.000000Z",
        "trigger" => "auto",
        "pre_tokens" => 178_204,
        "post_tokens" => 34_118,
        "session_id" => nil
      },
      more
    )
  end

  defp words(html, selector) do
    html |> LazyHTML.query(selector) |> LazyHTML.text() |> String.split() |> Enum.join(" ")
  end

  defp count(html, selector), do: html |> LazyHTML.query(selector) |> Enum.count()

  defp list(compactions) do
    (&View.list/1)
    |> render_component(compactions: compactions, href: &("/t?compact=" <> &1), now: @now)
    |> LazyHTML.from_fragment()
  end

  defp summary(compact, window \\ 200_000) do
    compact = Map.merge(Compactions.unread(nil, "c-1"), compact)

    (&View.summary/1)
    |> render_component(compact: compact, window: window, back: "/t", now: @now)
    |> LazyHTML.from_fragment()
  end

  describe "the list" do
    test "each row says why, when and how many tokens went, and opens its summary" do
      rows = [
        stored("a", %{"trigger" => "manual"}),
        stored("b", %{"post_tokens" => nil}),
        stored("c", %{"trigger" => nil, "pre_tokens" => nil})
      ]

      html =
        list(%{Compactions.decode(Compactions.json(rows, :claude, :read) |> json()) | count: 60})

      assert words(html, "#context-compactions-count") == "60"
      assert words(html, "#compaction-a") =~ "After /compact 178k → 34k"
      assert words(html, "#compaction-b") =~ "Compacted on its own from 178k"
      assert words(html, "#compaction-c") =~ "Compacted to 34k"
      assert LazyHTML.attribute(LazyHTML.query(html, "#compaction-a"), "href") == ["/t?compact=a"]
    end

    test "a row of Codex opens nothing and says so once below" do
      html = list(Compactions.shown(%{session() | compactions: [stored("t:1"), stored("t:2")]}))
      assert count(html, "a, button") == 0
      assert count(html, ".hero-lock-closed-micro") == 2
      assert words(html, "li") =~ "Summary encrypted by Codex"

      assert words(html, "#context-compactions-encrypted") ==
               "Codex encrypts its summaries, so they cannot be read here."
    end

    test "None yet stands only once the transcript was read" do
      unread = Compactions.shown(%{session() | compactions: [], compactions_backfilled_at: nil})
      assert words(list(unread), "section") == "Compactions Reading earlier ones"

      assert words(list(%{unread | state: :failed}), "section") ==
               "Compactions Earlier ones could not be read."

      assert words(list(%{unread | state: :read}), "section") == "Compactions None yet."
    end

    defp session,
      do: %Session{harness: :codex, compactions: [], compactions_backfilled_at: @at}
  end

  describe "the summary" do
    test "its bars stop at the end of the window, and a missing number has none" do
      html = summary(%{pre_tokens: 212_000, post_tokens: nil})
      assert words(html, "#compact-before") == "Before 212,000"

      assert LazyHTML.attribute(LazyHTML.query(html, "#compact-before-meter"), "aria-valuenow") ==
               ["100"]

      assert words(html, "#compact-after") == "After Not reported"
      assert count(html, "#compact-after-meter") == 0
      assert count(summary(%{pre_tokens: 9, post_tokens: 9}, nil), "[role=meter]") == 0
    end

    test "its top headings fold, the first two open, and no heading in code counts" do
      text = """
      Before.

      ## Goal
      ### Part
      Count.
      ```sh
      ## not a heading
      ```
      ## `Next` steps
      On.
      ## Notes
      Last.
      """

      html = summary(%{state: :ok, summary: text})
      assert words(html, "summary") == "Goal Next steps Notes"
      assert count(html, "details[open]") == 2
      assert words(html, "#compact-section-1") =~ "## not a heading"
      assert words(html, "#compact-section-1 h3") == "Part"
      assert words(html, "#compact-summary > .md-prose") == "Before."
      assert LazyHTML.attribute(LazyHTML.query(html, "#compact-copy"), "data-copy") == [text]
    end

    test "what cannot be read says why" do
      for {state, id, said} <- [
            {:gone, "gone", "The summary is no longer saved for this session."},
            {:encrypted, "encrypted",
             "Codex encrypts its summaries, so they cannot be read here."},
            {{:not_copied, "sparebox"}, "not-copied",
             "The summary stayed on sparebox. This copy has only its numbers."}
          ] do
        html = summary(%{state: state})
        assert words(html, "#compact-" <> id) == said
        assert count(html, "#compact-copy") == 0
      end
    end
  end

  test "the page reads nothing, Context reads the older ones once, and a row opens its summary",
       c do
    session = grok!(c)
    {:ok, view, _html} = live(c.conn, @path)
    render_async(view)
    assert Repo.get!(Session, session.id).compactions_backfilled_at == nil

    render_click(view, "inspect_tab", %{"tab" => "context"})
    render_async(view)
    assert Repo.get!(Session, session.id).compactions_total == 2
    assert has_element?(view, "#context-total + #context-compactions + #context-autonomy")
    assert has_element?(view, "#context-compactions-count", "2")

    view |> element(~s([id="compaction-g-1:1"])) |> render_click()
    assert_patch(view, @path <> "?compact=g-1%3A1")
    render_async(view)
    assert has_element?(view, "#compact-summary summary", "Goal")
    assert has_element?(view, "#compact-summary", "Count the slots of segment 1.")
    refute has_element?(view, "#inspector-context")
    # Escape steps back to the list, and the row it came from takes focus.
    assert has_element?(view, "#thread-inspector[data-back]")
    view |> element("#compact-back") |> render_click()
    assert_patch(view, @path)
    assert has_element?(view, ~s(#compactions-reveal[data-reveal="compaction-g-1:1"]))

    render_hook(view, "open_workbench", %{"id" => nil})
    view |> element("#workbench-context-toggle") |> render_click()
    view |> element("#workbench-compactions", "2 compactions") |> render_click()
    assert has_element?(view, ~s(#compactions-reveal[data-reveal="context-compactions-title"]))
  end

  test "the divider in the thread opens the same view, and closing it leaves the thread", c do
    grok!(c)
    {:ok, view, _html} = live(c.conn, @path)
    render_async(view)
    view |> element(~s([id="compact-open-g-1:0"])) |> render_click()
    render_async(view)
    assert has_element?(view, "#thread-inspector:not([data-back]) #compact-summary", "segment 0")
    render_click(view, "close_inspector")
    assert_patch(view, @path)
    refute has_element?(view, "#thread-inspector")

    # A reload has no divider to go back to.
    {:ok, view, _html} = live(c.conn, @path <> "?compact=g-1:0")
    render_async(view)
    assert has_element?(view, "#thread-inspector[data-back] #compact-summary", "segment 0")
  end

  test "a read that failed says so, and reads again when Context opens again", c do
    session = grok!(c)
    store = session.pointer["store"]
    File.rename!(store, store <> ".away")
    {:ok, view, _html} = live(c.conn, @path)
    render_click(view, "inspect_tab", %{"tab" => "context"})
    render_async(view)
    assert has_element?(view, "#context-compactions-failed")
    File.rename!(store <> ".away", store)
    render_click(view, "inspect_tab", %{"tab" => "context"})
    render_async(view)
    assert has_element?(view, "#context-compactions-count", "2")
  end

  describe "for a linked machine" do
    defp json(data), do: data |> Jason.encode!() |> Jason.decode!()
    defp tab(focus), do: Thread.load("triage-pm") |> RemoteTabs.json("context", focus) |> json()

    test "the first look has this machine read its transcript", c do
      session = grok!(c)

      assert %{"count" => 2, "state" => "read", "rows" => [%{"id" => "g-1:1"}, _older]} =
               tab(:all)["compactions"]

      assert Repo.get!(Session, session.id).compactions_total == 2
      {%{compactions: read}, _autonomy, _guard} = RemoteTabs.context(tab(:all))
      assert %{count: 2, state: :read, rows: [%{summary?: true, trigger: :manual} | _]} = read

      assert {%{compactions: nil}, _, _} =
               RemoteTabs.context(Map.delete(tab(:all), "compactions"))
    end

    test "a link for one domain gets no row of a session of the other", c do
      other = ToolsHelpers.session!(c.s.pm, %{domain: :personal, status: :ended})
      session = grok!(c, %{domain: :work, compactions_backfilled_at: @at, compactions_total: 60})

      rows = [
        stored("g-1:1", %{"session_id" => session.id}),
        stored("g-1:0", %{"session_id" => other.id})
      ]

      session = session |> Ecto.Changeset.change(compactions: rows) |> Repo.update!()

      assert %{"count" => 1, "rows" => [%{"id" => "g-1:1"}]} = tab(:work)["compactions"]
      health = Thread.load("triage-pm") |> RemoteHealth.json(session, :work) |> json()
      assert %{"count" => 1, "last_at" => "2027-01-02T08:00:00.000000Z"} = health["compactions"]
    end

    test "an opened project's thread and an older Ontic have no chip", c do
      session = grok!(c, %{compactions: [stored("g-1:0")], compactions_total: 1})
      thread = Thread.load("triage-pm")
      assert RemoteHealth.json(thread, session, {:opened, :work})["compactions"] == nil
      assert RemoteHealth.decode(%{"context" => %{}}).compactions == nil
    end

    test "it serves the summary of Grok and none of Codex", c do
      session = grok!(c)
      thread = Thread.load("triage-pm")
      assert %{summary: "## Goal" <> _} = Remote.compaction_json(thread, "g-1:0", nil)

      ask = fn id ->
        build_conn()
        |> Map.put(:params, %{"slug" => "triage-pm", "id" => id})
        |> Plug.Conn.assign(:peer_domains, [:work, :personal])
        |> ThreadTabsController.call(:compaction)
      end

      assert ask.("g-1:0").status == 200
      for id <- ["g-2:0", "g-1:9", "../g-1:0"], do: assert(ask.(id).status == 404)
      session |> Ecto.Changeset.change(harness: :codex) |> Repo.update!()
      assert ask.("g-1:0").status == 404
    end
  end
end
