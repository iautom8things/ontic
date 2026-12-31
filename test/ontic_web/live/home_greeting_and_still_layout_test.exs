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
        refs = %{"fact_ids" => [Ecto.UUID.generate()]}
        {:ok, Repo.insert!(%Item{kind: :report, summary: summary, refs: refs})}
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
    defp strip(snapshot, working \\ 0) do
      here = %{
        name: "boathouse",
        enabled: true,
        status: :online,
        allowed_domains: [:work],
        snapshot: snapshot
      }

      away = %{here | name: "cedar", status: :offline}
      ops = Attention.live_operations(peers: [here, away])

      (&HomeOpsComponents.live_ops_strip/1)
      |> render_component(ops: ops, working: working, now: ops.at)
      |> LazyHTML.from_fragment()
    end

    defp count(html, selector), do: html |> LazyHTML.query(selector) |> Enum.count()

    defp assert_still(html, counter, label) do
      assert count(html, ".o-live-dot") == 0
      assert html |> LazyHTML.query("#live-ops-idle") |> LazyHTML.text() |> String.trim() == label

      assert html
             |> LazyHTML.query("#live-ops-#{counter} [data-tone]")
             |> LazyHTML.text()
             |> String.trim() == "1"
    end

    @tag spec: "ontic.attention.live_operations_strip"
    test "a watched pull request keeps the links but only a working agent lights the dot" do
      pr = %{"id" => "watch", "repo_slug" => "garden/beds", "pr_number" => 7}
      watched = strip(%{"pr_watches" => [pr]})
      assert_still(watched, "prs", "No agent runs")

      for id <- ~w(agents flows workers prs watches),
          do: assert(count(watched, "#live-ops-" <> id) == 1)

      assert count(strip(%{}, 1), ".o-live-dot") == 1
    end

    @tag spec: "ontic.attention.live_operations_strip"
    test "a peer's queued flows and waiting or queued workers still count without pulsing" do
      worker = fn state -> strip(%{"workers" => [%{"ref" => "beds", "state" => state}]}) end
      flow = fn status -> strip(%{"flows" => [%{"id" => "water", "status" => status}]}) end
      assert_still(worker.("waiting"), "workers", "Waiting")
      assert_still(worker.("queued"), "workers", "Waiting")
      assert_still(flow.("queued"), "flows", "Waiting")
      assert count(worker.("running"), ".o-live-dot") == 1
      assert count(flow.("running"), ".o-live-dot") == 1
      assert strip(%{}) |> LazyHTML.query("#live-ops-quiet") |> LazyHTML.text() =~ "No agent runs"
    end

    @tag spec: "ontic.attention.live_operations_strip"
    test "a local flow lights the dot only once it runs" do
      run =
        Repo.insert!(%Ontic.Flows.Run{
          title: "Water",
          domain: :work,
          mode: :parallel,
          status: :queued
        })

      assert_still(strip(%{}), "flows", "Waiting")
      Repo.update!(Ecto.Changeset.change(run, status: :running))
      assert count(strip(%{}), ".o-live-dot") == 1
    end

    @tag spec: "ontic.attention.live_operations_strip"
    test "a local worker keeps its count while waiting but only pulses when running" do
      Ontic.WorkersHelpers.insert_worker!(%{ticket_ref: "beds", repo: "garden", status: :started})
      session = Ontic.WorkersHelpers.worker_session!("beds", %{status: :waiting})
      assert_still(strip(%{}), "workers", "Waiting")

      {:ok, _} =
        Ledger.transact(:owner, "Resume worker", fn _ ->
          {:ok, Repo.update!(Ecto.Changeset.change(session, status: :running))}
        end)

      assert count(strip(%{}), ".o-live-dot") == 1
    end

    @tag spec: "ontic.attention.live_operations_strip"
    test "a worker blocked on approval stays quiet even before its session changes status" do
      Ontic.WorkersHelpers.insert_worker!(%{ticket_ref: "beds", repo: "garden", status: :started})
      session = Ontic.WorkersHelpers.worker_session!("beds", %{status: :running, turn: 1})
      row = %{agent_id: session.agent_id, session_id: session.id, project_id: session.project_id}
      call = %Ontic.Runtime.Gate.Call{tool: "Bash", command: "git push"}
      {:ok, _} = Holds.open_tool(row, call, :remote_delete, "delete")
      assert_still(strip(%{}), "workers", "Waiting")
    end

    @tag spec: "ontic.attention.live_operations_strip"
    test "names each machine on a quiet pill, not on a plate of ink" do
      for name <- ~w(boathouse cedar) do
        [class] =
          strip(%{})
          |> LazyHTML.query("#live-ops-host-#{name} [data-instance=#{name}]")
          |> LazyHTML.attribute("class")

        assert "bg-well" in String.split(class)
        refute "bg-ink" in String.split(class)
      end
    end
  end
end
