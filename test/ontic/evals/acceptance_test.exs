Code.require_file("../backfill/backfill_helper.exs", __DIR__)
Code.require_file("evals_helper.exs", __DIR__)

defmodule Ontic.Evals.AcceptanceTest do
  use Ontic.DataCase, async: true

  import Ontic.EvalsHelper
  import Ontic.ToolsHelpers, only: [seed!: 0, clean_secrets: 1]

  alias Ontic.Evals.Acceptance

  @moduletag :evals

  setup :clean_secrets

  @tag spec: "ontic.evals.acceptance_beside"
  test "shows the newest run of a project with who graded it" do
    %{triage: triage} = seed!()
    Ontic.BackfillHelper.questions!(triage, 10)
    now = DateTime.utc_now()
    run!(triage, :claude, %{started_at: DateTime.add(now, -60)})
    run = run!(triage, :claude, %{started_at: now})
    answer!(run, 1, %{grade: :right, graded_by: :owner})
    answer!(run, 2)

    assert [%{run: shown, passing: 1, answered: 2, graded_by: ["owner"]}] =
             Enum.filter(Acceptance.list(), &(&1.project.id == triage.id))

    assert shown.id == run.id
  end
end
