defmodule OnticWeb.Studio.TrendsTest do
  use OnticWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Ontic.Agents
  alias Ontic.Evals.{Check, Experiment, Room, Side, Suite, Task, Trial, Verdict}
  alias Ontic.Repo
  alias OnticWeb.Studio.Source
  alias OnticWeb.StudioTrends

  @moduletag :web_pages
  @moduletag spec: "ontic.studio.trends"

  setup do
    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "harbor-helper",
        name: "Harbor helper",
        kind: :chat,
        instructions: "Keep it small.",
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask
      })

    %{agent: agent, task: task!("t")}
  end

  # A changed file makes a new suite of the same folder.
  defp task!(digest) do
    suite = Repo.insert!(%Suite{name: "Harbor", folder: "/harbor", digest: digest})
    Repo.insert!(%Task{suite_id: suite.id, name: "Tide", path: "tide.md", digest: digest})
  end

  defp test!(ctx, days_ago, fields \\ []) do
    {text, fields} = Keyword.pop(fields, :text, "Keep it small.")
    {verdicts, fields} = Keyword.pop(fields, :verdicts, [])

    experiment =
      Repo.insert!(
        struct!(
          %Experiment{
            title: "A change",
            agent_id: ctx.agent.id,
            task_id: ctx.task.id,
            main_check: "stays small",
            harness: :claude,
            profile: "work",
            model: "opus",
            reported_model: "claude-opus-5-5",
            status: :done,
            started_at: DateTime.add(DateTime.utc_now(), -days_ago, :day)
          },
          fields
        )
      )

    side =
      Repo.insert!(%Side{
        experiment_id: experiment.id,
        name: :today,
        text_path: "today.md",
        text_digest: Room.digest(text)
      })

    for {round, passed, runs} <- verdicts do
      Repo.insert!(%Verdict{
        experiment_id: experiment.id,
        round: round,
        verdict: :no_difference_seen,
        today_passed: passed,
        today_runs: runs,
        changed_passed: 0,
        changed_runs: runs
      })
    end

    %{experiment: experiment, side: side}
  end

  test "each finished test is a point with its model and the version of the text", ctx do
    test!(ctx, 4, verdicts: [{:first, 8, 20}, {:second, 9, 20}, {:safety, 0, 100}])
    test!(ctx, 3, verdicts: [{:first, 18, 20}], reported_model: "claude-opus-5-6")

    # A save that leaves the text alone is no new version of it.
    {:ok, %{agent: agent}} = Agents.update(:owner, ctx.agent, %{effort: :high}, 1)
    {:ok, _agent} = Agents.update(:owner, agent, %{instructions: "Keep it tiny."}, 2)
    test!(ctx, 2, verdicts: [{:first, 19, 20}], text: "Keep it tiny.")

    # What was only tried, a rule that never goes and a known case say nothing of the agent.
    test!(ctx, 1, verdicts: [{:first, 1, 20}], text: "Never saved.")
    test!(ctx, 1, verdicts: [{:first, 1, 20}], always_present: true)
    test!(ctx, 1, verdicts: [{:first, 1, 20}], kind: :known_same)

    assert [%{title: "Tide", about: "Harbor helper", points: points}] = Source.trends()

    assert [
             %{count: {17, 40}, model: "Claude Opus 5.5", version: 1},
             %{count: {18, 20}, model: "Claude Opus 5.6", version: 1},
             %{count: {19, 20}, model: "Claude Opus 5.5", version: 3}
           ] = points
  end

  test "a test that was stopped counts the runs it has, and one that runs waits", ctx do
    for status <- [:stopped, :running] do
      made = test!(ctx, 1, status: status)

      for {pair, passed} <- [{1, true}, {2, false}, {3, true}] do
        trial =
          Repo.insert!(%Trial{
            experiment_id: made.experiment.id,
            side_id: made.side.id,
            task_id: ctx.task.id,
            pair: pair,
            status: :ended,
            ending: :finished
          })

        Repo.insert!(%Check{trial_id: trial.id, name: "small", main: true, passed: passed})
      end
    end

    assert [%{points: [%{count: {2, 3}}]} = trend] = Source.trends()

    html = render_component(&StudioTrends.trend/1, id: "trend", trend: trend)
    assert count(html, "[data-hollow]") == 1
    assert text(html, "#trend ol") =~ ~r/2 of 3\s+passed/
    assert text(html, "#trend-few") =~ ~r/10 runs or more, and there\s+are none/
    assert count(html, "polyline") == 0
  end

  test "the line leaves out a thin test and breaks where the task changed", ctx do
    test!(ctx, 5, verdicts: [{:first, 6, 20}])
    test!(ctx, 4, verdicts: [{:first, 2, 3}])
    test!(ctx, 3, verdicts: [{:first, 19, 20}], reported_model: "claude-opus-5-6")
    new = %{ctx | task: task!("t2")}
    test!(new, 2, verdicts: [{:first, 9, 20}], reported_model: "claude-opus-5-6")
    test!(new, 1, verdicts: [{:first, 10, 20}], reported_model: "claude-opus-5-6")

    [trend] = Source.trends()
    html = render_component(&StudioTrends.trend/1, id: "trend", trend: trend)

    assert ["10.0,70 50.0,5", "70.0,55 90.0,50"] =
             html
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("polyline")
             |> LazyHTML.attribute("points")

    assert count(html, "[data-hollow]") == 1
    assert count(html, "[data-change=model]") == 1
    assert count(html, "[data-change=task]") == 1
    # 6 of 20 to 19 of 20 is a move. Nothing moves across the new task.
    assert count(html, ".hero-arrow-up-micro") == 1
    assert count(html, ".hero-arrow-down-micro") == 0
    assert count(html, "#trend-table tbody tr") == 5
  end

  defp count(html, selector),
    do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector) |> Enum.count()

  defp text(html, selector),
    do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector) |> LazyHTML.text()
end
