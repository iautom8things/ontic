defmodule OnticWeb.WorkerComponentsTest do
  # The /workers summary strip and a worker's five-stop track, rendered alone.
  use ExUnit.Case, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias OnticWeb.WorkerComponents

  defp doc(html), do: LazyHTML.from_fragment(html)

  defp ids(doc, selector),
    do: doc |> LazyHTML.query(selector) |> LazyHTML.attribute("id")

  defp classes(doc, selector) do
    doc
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute("class")
    |> Enum.map(&String.split/1)
  end

  @zero %{running: 0, idle: 0, waiting: 0, broken: 0, over: 0, total: 0, finished: 0}

  @tag spec: "ontic.workers.page_lists_workers"
  test "the stats line names only the counts above zero, and draws nothing when all are zero" do
    stats = fn counts ->
      render_component(&WorkerComponents.stats/1, counts: Map.merge(@zero, counts))
    end

    assert stats.(%{}) |> doc() |> ids("#workers-stats") == []

    doc = stats.(%{running: 2, broken: 1, total: 3}) |> doc()

    assert ids(doc, "#workers-stats > button[aria-pressed=false]") ==
             ~w(workers-stats-running workers-stats-stuck)

    assert doc |> LazyHTML.query("#workers-stats-running") |> LazyHTML.text() =~ "2 running"
  end

  @tag spec: "ontic.workers.worker_object"
  test "a running worker counts from its open turn, and an idle one reads its PR with no clock" do
    now = ~U[2026-12-19 12:00:00Z]

    view = %{
      state: :running,
      session: %{started_at: ~U[2026-12-19 08:00:00Z]},
      worker: %{stage: :working, pr_number: nil},
      now: now
    }

    assert WorkerComponents.state_text(view, 4) == "Running for 4 h"

    # Woken after an idle spell, it counts from the turn it runs now.
    woken = Map.put(view, :turn_start, ~U[2026-12-19 11:48:00Z])
    assert WorkerComponents.state_text(woken, 4) == "Running for 12 min"

    idle = %{view | state: :idle}
    assert WorkerComponents.state_text(idle, 4) == "Idle"

    assert WorkerComponents.state_text(%{idle | worker: %{stage: :pr_open, pr_number: 446}}, 4) ==
             "PR open"

    assert WorkerComponents.state_text(%{idle | worker: %{stage: :merged, pr_number: 446}}, 4) ==
             "Merged"
  end

  @tag spec: "ontic.web.threads.req.activity_runs_on"
  test "Activity names its Idle section even when no worker is active" do
    view = %{
      worker: %{
        ticket_ref: "ont-1",
        title: "Count active workers",
        stage: :pr_open,
        pr_number: 446
      },
      state: :idle,
      mark: :template,
      runs_on: %{harness: :claude, model: "claude-opus-5-5"}
    }

    doc =
      render_component(&OnticWeb.Components.ThreadTrustComponents.inspector_work/1,
        workers: [view]
      )
      |> doc()

    assert ids(doc, "#inspector-workers") == []

    assert ids(doc, "#inspector-idle-workers[aria-labelledby=inspector-idle-workers-title]") ==
             ["inspector-idle-workers"]

    assert doc |> LazyHTML.query("#inspector-idle-workers-title") |> LazyHTML.text() =~ "Idle"
    assert doc |> LazyHTML.query("#insp-worker-ont-1") |> LazyHTML.text() =~ "PR open"
  end

  @tag spec: ["ontic.workers.worker_object", "ontic.workers.federated_list"]
  test "a peer's card wears its mark, reads Working and draws its Last action in ink" do
    track_doc = render_component(&WorkerComponents.track/1, id: "t", stage: :checks) |> doc()
    assert length(classes(track_doc, "#t > li")) == 5

    assert WorkerComponents.remote_state_text("queued", 4, "annex") ==
             "Queued on annex, all 4 slots busy"

    worker = %{
      key: "annex--bw-ev4",
      instance: "annex",
      ref: "bw-ev4",
      title: "Fix the tunnel",
      state: "running",
      stage: :working,
      cap: 4,
      last_action: "ran mix test",
      project: "support-triage",
      session_id: nil,
      harness: :codex,
      mark: Ontic.Fleet.Remote.mark_of(%{"shape" => 7, "hue" => 5}),
      at: nil,
      down: false,
      domain: :work
    }

    html =
      doc(render_component(&WorkerComponents.remote_worker_object/1, worker: worker))

    assert LazyHTML.query(html, "#worker-annex--bw-ev4-mark[data-mark=pick]") |> Enum.any?()

    assert LazyHTML.query(html, "#worker-annex--bw-ev4-state") |> LazyHTML.text() =~
             "Working"

    assert "text-ink" in hd(classes(html, "#worker-annex--bw-ev4-last"))

    # On the phone a peer's worker is a flat row: the machine, the harness
    # and the state share one line, and its Last action stays on the desk.
    assert "max-desk:bg-transparent" in hd(classes(html, "#worker-annex--bw-ev4"))

    assert LazyHTML.query(html, "#worker-annex--bw-ev4-meta-state") |> LazyHTML.text() =~
             "Working"

    assert "max-desk:hidden" in hd(classes(html, "#worker-annex--bw-ev4-last"))

    thread =
      doc(
        render_component(&WorkerComponents.remote_worker_object/1,
          worker: worker,
          in_thread: true
        )
      )

    assert ids(thread, "#worker-annex--bw-ev4-meta-state") == []
  end

  defp running_view(ref) do
    %{
      worker: %Ontic.Workers.Worker{
        ticket_ref: ref,
        title: "Fallback without Docker",
        repo: "org/repo",
        mode: :ticket,
        target: :local,
        domain: :work,
        harness: :claude,
        stage: :working,
        status: :started,
        session_ids: [],
        inserted_at: DateTime.utc_now(),
        started_at: DateTime.utc_now()
      },
      session: %Ontic.Sessions.Session{
        harness: :claude,
        model: "opus",
        profile: nil,
        domain: :work,
        status: :running,
        started_at: DateTime.utc_now()
      },
      runs_on: %{
        harness: :claude,
        model: "opus",
        effort: nil,
        profile: nil,
        domain: :work,
        permission: :ask
      },
      state: :running,
      starter: "you",
      holds: [],
      pending_holds: [],
      ticket: nil,
      pr: nil,
      last: nil,
      position: nil,
      now: DateTime.utc_now()
    }
  end

  @tag spec: ["ontic.workers.worker_object", "ontic.web.shell.req.phone_rows"]
  test "on the phone a /workers worker is one flat row: harness, model and state on one line, Row actions at its end" do
    html =
      doc(
        render_component(&WorkerComponents.worker_object/1, view: running_view("bw-row"), cap: 4)
      )

    card = hd(classes(html, "#worker-bw-row"))
    assert ~w(max-desk:border-x-0 max-desk:bg-transparent max-desk:shadow-none) -- card == []

    meta = LazyHTML.query(html, "#worker-bw-row-meta")
    assert "desk:hidden" in hd(classes(html, "#worker-bw-row-meta"))
    assert LazyHTML.query(meta, "svg[data-harness=claude]") |> Enum.any?()
    assert LazyHTML.text(meta) =~ "Opus"
    assert LazyHTML.text(meta) =~ "Running for 0 min"

    # The title's link covers the row; Row actions holds Stop and the rest.
    assert "max-desk:after:inset-0" in hd(classes(html, "a#worker-bw-row-title"))
    assert ids(html, "#worker-bw-row [data-row-menu]") == ["worker-bw-row-row-menu"]

    # The desk's sentence, track and buttons stay on the desk.
    assert "max-desk:hidden" in hd(classes(html, "#worker-bw-row-run"))
    assert "max-desk:hidden" in hd(classes(html, "#worker-bw-row-actions"))

    # In its own thread the worker keeps the card.
    thread =
      doc(
        render_component(&WorkerComponents.worker_object/1,
          view: running_view("bw-row"),
          cap: 4,
          in_thread: true
        )
      )

    assert ids(thread, "#worker-bw-row-meta, #worker-bw-row-row-menu") == []
    refute "max-desk:bg-transparent" in hd(classes(thread, "#worker-bw-row"))
  end

  @tag spec: "ontic.workers.worker_object"
  test "a problem the worktree's setup named shows on a started worker's card" do
    view = %{
      worker: %Ontic.Workers.Worker{
        ticket_ref: "bw-deg-1",
        title: "Report on Docker",
        repo: "org/repo",
        mode: :ticket,
        target: :local,
        domain: :work,
        harness: :claude,
        stage: :working,
        status: :started,
        setup_log: "mix deps.get failed: no route to host",
        session_ids: [],
        inserted_at: DateTime.utc_now(),
        started_at: DateTime.utc_now()
      },
      session: %Ontic.Sessions.Session{
        harness: :claude,
        model: "opus",
        profile: nil,
        domain: :work,
        status: :running,
        started_at: DateTime.utc_now()
      },
      runs_on: %{
        harness: :claude,
        model: "opus",
        effort: nil,
        profile: nil,
        domain: :work,
        permission: :ask
      },
      state: :running,
      starter: "you",
      holds: [],
      pending_holds: [],
      ticket: nil,
      pr: nil,
      last: nil,
      position: nil,
      now: DateTime.utc_now()
    }

    html = doc(render_component(&WorkerComponents.worker_object/1, view: view, cap: 4))

    assert LazyHTML.query(html, "#worker-bw-deg-1-setup-problem") |> LazyHTML.text() =~
             "Its worktree setup reported a problem: mix deps.get failed: no route to host"

    # Must NOT be buried inside collapsed <details> More details, and stays
    # on the phone row as a hold or a failure does.
    assert LazyHTML.query(html, "#worker-bw-deg-1-more #worker-bw-deg-1-setup-problem")
           |> Enum.empty?()

    refute LazyHTML.query(html, "#worker-bw-deg-1-setup-problem[class*='max-desk:hidden']")
           |> Enum.any?()
  end
end
