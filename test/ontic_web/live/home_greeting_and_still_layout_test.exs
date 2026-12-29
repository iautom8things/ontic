Code.require_file("../../ontic/workers/helpers.exs", __DIR__)

defmodule OnticWeb.HomeGreetingAndStillLayoutTest do
  # Home greets by the reader's own clock, and what stands above the Waiting on you
  # cards comes with the first paint and stays while an answered card keeps its place.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Ontic.RuntimeCase, only: [eventually: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{Attention, FleetStub, Holds, Ledger, Repo, ToolsHelpers}
  alias Ontic.Pending.Item
  alias OnticWeb.Components.HomeOpsComponents

  setup :register_and_log_in_owner

  setup do
    seeds = ToolsHelpers.seed!()
    FleetStub.use_stub!()
    %{s: seeds}
  end

  defp report!(summary) do
    {:ok, {_change, item}} =
      Ledger.transact({:system, :test}, "Raised a report", fn _change ->
        {:ok, Repo.insert!(%Item{kind: :report, summary: summary, refs: %{}})}
      end)

    item
  end

  defp decision!(s) do
    session = ToolsHelpers.session!(s.pm)
    row = %{agent_id: s.pm.id, session_id: session.id, project_id: s.triage.id, turn: 1}
    ask = %{topic: "The beds", question: "Order the seeds now?", options: ["Yes", "Later"]}
    {:ok, hold} = Holds.open_decision_ask(row, ask)
    hold
  end

  defp lead(html) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query("#home-lead")
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  # A zone whose clock reads `hour` now. The sign of an Etc zone is turned around.
  defp zone_at(hour) do
    ahead = Integer.mod(hour - DateTime.utc_now().hour + 12, 24) - 12
    "Etc/GMT" <> if(ahead > 0, do: "-#{ahead}", else: "+#{-ahead}")
  end

  describe "the lead line" do
    @tag spec: "ontic.attention.local_greeting"
    test "greets by the browser's clock, and only once the browser gave its zone", %{conn: conn} do
      report!("The seeds came")
      Attention.refresh()

      refute conn |> get("/") |> html_response(200) =~ ~r/Morning|Afternoon|Evening/

      {:ok, view, _html} = live(conn, "/")
      assert view |> render() |> lead() =~ ~r/\A\d+ things? needs? you\.\z/

      for {hour, word} <- [{8, "Morning"}, {14, "Afternoon"}, {20, "Evening"}] do
        conn = put_connect_params(conn, %{"browser_zone" => zone_at(hour)})
        {:ok, view, _html} = live(conn, "/")
        assert view |> render() |> lead() =~ ~r/\A#{word}\. \d+ things? needs? you\.\z/
      end
    end
  end

  describe "the first paint" do
    @tag spec: "ontic.attention.live_operations_strip"
    test "brings the operations strip with the lead line, never after it", %{conn: conn} do
      report!("The seeds came")
      Attention.refresh()

      # What the page reads later has not come back yet.
      {:ok, _view, html} = live(conn, "/")
      page = LazyHTML.from_document(html)

      assert Enum.count(LazyHTML.query(page, "#home-live-ops")) == 1
      assert Enum.count(LazyHTML.query(page, "#home-lead")) == 1
    end
  end

  describe "while an answer can be taken back" do
    @tag spec: "ontic.attention.answered_stays"
    test "the lead line and the batch buttons stay, with the counts as they are now",
         %{conn: conn, s: s} do
      [first, _second] = for words <- ["The seeds came", "The timer runs"], do: report!(words)
      hold = decision!(s)
      Attention.refresh()

      {:ok, view, _html} = live(conn, "/")
      render_async(view)
      thumbs = Enum.count(Attention.batch_candidates(Attention.state().rows).thumbs_up)
      assert has_element?(view, "#att-batch-thumbs", "Thumbs up all #{thumbs}")

      view |> element("#object-decision-#{hold.ref}-opt-0") |> render_click()
      kept = "#waiting-row-decision-#{hold.ref}-answered"
      assert eventually(fn -> has_element?(view, kept, "You chose Yes.") end, 5_000)

      # Every report goes, so nothing waits and no batch is left to act on.
      assert {:ok, _} =
               Attention.batch_thumbs_up(
                 Attention.batch_candidates(Attention.state().rows).thumbs_up
               )

      :ok = Attention.broadcast()
      none_left = "#att-batch-thumbs[disabled]"
      assert eventually(fn -> has_element?(view, none_left, "Thumbs up all 0") end, 5_000)

      n = Attention.count()
      assert view |> render() |> lead() =~ ~r/\A#{n} things? needs? you\.\z/
      assert has_element?(view, "#home-lead + #waiting-on-you")
      refute has_element?(view, "#home-empty")

      # Undo ends the hold. The batch buttons follow their counts again.
      view |> element(kept <> "-undo") |> render_click()
      assert eventually(fn -> not has_element?(view, kept) end, 5_000)
      refute has_element?(view, "#att-batch-thumbs")
      refute has_element?(view, "#waiting-row-item-#{first.id}")
    end
  end

  describe "the operations strip" do
    defp strip(running) do
      ops = %{
        active_flows: %{count: 0, running: 0, queued: 0, local: 0, remote: 0},
        running_workers: %{count: running, local: running, remote: 0},
        watched_prs: %{count: 2, local: 2, remote: 0, failing: 0},
        active_watches: %{count: 0, paused: 0, next_wake_at: nil},
        hosts: [host("atelier", :online), host("cedar", :offline)],
        quiet?: false,
        at: DateTime.utc_now()
      }

      (&HomeOpsComponents.live_ops_strip/1)
      |> render_component(ops: ops, working: 0, now: ops.at)
      |> LazyHTML.from_fragment()
    end

    defp host(name, status),
      do: %{name: name, status: status, workers: 0, flows: 0, path: "/instances?tab=machines"}

    defp count(html, selector), do: html |> LazyHTML.query(selector) |> Enum.count()

    @tag spec: "ontic.attention.live_operations_strip"
    test "pulses while a worker runs, and not for watched pull requests alone" do
      assert count(strip(1), ".o-live-dot") == 1

      watched = strip(0)
      assert count(watched, ".o-live-dot") == 0
      assert watched |> LazyHTML.query("#live-ops-idle") |> LazyHTML.text() =~ "No agent runs"

      for id <- ~w(agents flows workers prs watches),
          do: assert(count(watched, "#live-ops-" <> id) == 1)
    end

    @tag spec: "ontic.attention.live_operations_strip"
    test "names each machine on a quiet pill, not on a plate of ink" do
      for name <- ~w(atelier cedar) do
        [class] =
          strip(1)
          |> LazyHTML.query("#live-ops-host-#{name} [data-instance=#{name}]")
          |> LazyHTML.attribute("class")

        assert "bg-well" in String.split(class)
        refute "bg-ink" in String.split(class)
      end
    end
  end
end
