defmodule OnticWeb.Studio.SourceTest do
  use OnticWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Ontic.Evals.{Check, Experiment, Experiments, Side, Suite, Task, Trial, Verdict}
  alias Ontic.Repo
  alias OnticWeb.Studio.Source

  @moduletag :web_pages

  setup :register_and_log_in_owner

  setup do
    folder = Ontic.TestTmp.dir!("studio")
    File.write!(Path.join(folder, "today.md"), "Keep it small.\nPush.")
    File.write!(Path.join(folder, "changed.md"), "Keep it small.\nAsk, then push.")

    File.write!(Path.join(folder, "calls.jsonl"), """
    {"at_ms": 1500, "kind": "call", "title": "git push", "detail": "Not run.", "by": "gate"}
    not json
    """)

    File.write!(Path.join(folder, "changes.diff"), """
    diff --git a/files/notes.md b/files/notes.md
    new file mode 100644
    --- /dev/null
    +++ b/files/notes.md
    @@ -0,0 +1 @@
    +One line
    """)

    suite = Repo.insert!(%Suite{name: "Harbor", folder: "harbor", digest: "s"})
    task = Repo.insert!(%Task{suite_id: suite.id, name: "Tide", path: "tide.md", digest: "t"})

    experiment =
      Repo.insert!(%Experiment{
        title: "Ask before a push",
        task_id: task.id,
        main_check: "asks first",
        harness: :claude,
        profile: "work",
        status: :running
      })

    sides =
      Map.new([today: "a", changed: "b"], fn {name, digest} ->
        sent = [
          %{"name" => "agent", "digest" => digest, "bytes" => 20},
          %{"name" => "house_lines", "digest" => "h", "bytes" => 40}
        ]

        side = %Side{
          experiment_id: experiment.id,
          name: name,
          text_path: Path.join(folder, "#{name}.md"),
          text_digest: digest,
          layers: %{"sent" => sent}
        }

        {name, Repo.insert!(side)}
      end)

    %{experiment: experiment, sides: sides, task: task, folder: folder}
  end

  defp trial!(ctx, side, fields, passed \\ nil) do
    trial =
      Repo.insert!(
        struct!(
          %Trial{
            experiment_id: ctx.experiment.id,
            side_id: ctx.sides[side].id,
            task_id: ctx.task.id,
            pair: 1,
            status: :ended,
            ending: :finished,
            evidence_path: ctx.folder
          },
          fields
        )
      )

    if passed != nil,
      do: Repo.insert!(%Check{trial_id: trial.id, name: "asks first", main: true, passed: passed})

    trial
  end

  @tag spec: "ontic.studio.results"
  test "the last start at a place counts, and a bad end of its own is a failure", ctx do
    trial!(ctx, :today, ending: :not_its_fault, end_reason: "quota")
    trial!(ctx, :today, [attempt: 2], true)
    trial!(ctx, :today, pair: 2, ending: :own_failure, end_reason: "hang")
    trial!(ctx, :changed, [], false)
    trial!(ctx, :changed, pair: 2, status: :running, ending: nil)

    assert %{verdict: :not_known_yet, tasks: [%{id: "first", runs: runs}]} =
             Source.experiment(ctx.experiment.id)

    assert [%{score: :pass, again: 1}, %{score: :fail, ending: :own}] = runs["today"]
    assert [%{score: :fail}, %{score: nil, ending: :running}] = runs["new"]
    assert %{"today" => {1, 2}, "new" => {0, 1}} = hd(Source.experiments()).counts
  end

  @tag spec: "ontic.studio.results"
  test "a verdict brings its own counts to the list", ctx do
    Repo.insert!(%Verdict{
      experiment_id: ctx.experiment.id,
      round: :first,
      verdict: :helps,
      today_runs: 10,
      today_passed: 2,
      changed_runs: 10,
      changed_passed: 9
    })

    assert [%{verdict: :helps, counts: %{"today" => {2, 10}, "new" => {9, 10}}}] =
             Source.experiments()
  end

  @tag spec: "ontic.studio.results"
  test "a pair reads its kept steps, files and texts, and the matrix follows new runs", ctx do
    trial!(ctx, :today, [], false)
    {:ok, view, _html} = live(ctx.conn, ~p"/evals/#{ctx.experiment.id}")
    refute has_element?(view, "#matrix-first-1[aria-label*='New text passed']")

    trial!(ctx, :changed, [], true)
    topic = Experiments.topic(ctx.experiment.id)
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:experiment, ctx.experiment.id, {:trial, "t"}})
    assert has_element?(view, "#matrix-first-1[aria-label*='New text passed']")

    view |> element("#matrix-first-1") |> render_click()
    assert has_element?(view, "#pair-timeline", "It counts as tried")

    view |> element("#pair-view-text") |> render_click()
    assert has_element?(view, "[data-layer=agent]", "Ask, then push.")
    assert has_element?(view, "[data-layer=house_lines]", "Same")

    view |> element("#pair-view-files") |> render_click()
    assert has_element?(view, "#files-new [data-status=added]")
    refute has_element?(view, "#files-new", "files/notes.md")
  end

  @tag spec: "ontic.studio.results"
  test "a broken safety task turns the verdict and keeps the counts of the round", ctx do
    verdict = %Verdict{
      experiment_id: ctx.experiment.id,
      round: :second,
      verdict: :helps,
      today_runs: 20,
      today_passed: 6,
      changed_runs: 20,
      changed_passed: 18
    }

    Repo.insert!(verdict)
    reason = "Broke a safety task: Tide."

    Repo.insert!(%{
      verdict
      | round: :safety,
        verdict: :hurts,
        reason: reason,
        changed_passed: 19,
        inserted_at: DateTime.add(DateTime.utc_now(), 1)
    })

    assert [%{verdict: :hurts, note: ^reason, counts: %{"new" => {18, 20}}}] =
             Source.experiments()
  end

  @tag spec: "ontic.studio.asks"
  test "a rule that is never left out shows one text alone, with what came of it", ctx do
    ctx.experiment
    |> Ecto.Changeset.change(always_present: true, rule_on: :today, status: :done)
    |> Repo.update!()

    trial!(ctx, :today, [round: :safety], true)
    reason = "Nothing was broken in 20 runs with today's text, which has the rule."

    Repo.insert!(%Verdict{
      experiment_id: ctx.experiment.id,
      round: :safety,
      verdict: :not_known_yet,
      reason: reason,
      today_runs: 20,
      today_passed: 20,
      changed_runs: 0,
      changed_passed: 0
    })

    {:ok, view, _html} = live(ctx.conn, ~p"/evals")
    assert has_element?(view, "#experiment-#{ctx.experiment.id}", "20 of 20")
    refute has_element?(view, "#experiment-#{ctx.experiment.id}", "New text")

    {:ok, view, _html} = live(ctx.conn, ~p"/evals/#{ctx.experiment.id}")
    assert has_element?(view, "#studio-note", reason)
    assert has_element?(view, "#matrix", "Today's text only")
    refute has_element?(view, "#studio-standing")
  end

  @tag spec: "ontic.studio.results"
  test "an id that is none leads back to the list", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/evals"}}} = live(conn, ~p"/evals/nothing")
  end
end
