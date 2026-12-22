Code.require_file("../backfill/backfill_helper.exs", __DIR__)
Code.require_file("evals_helper.exs", __DIR__)

defmodule Ontic.Evals.VerdictTest do
  # The grading verdict, the Grok slide and the rehearsal-first rule, over
  # eval_runs rows written as fixtures (ontic.evals.grading_verdict,
  # ontic.evals.rehearsal_first_per_harness).
  use Ontic.DataCase, async: true

  @moduletag :evals

  import Ontic.EvalsHelper
  import Ontic.ToolsHelpers, only: [seed!: 0, clean_secrets: 1]

  alias Ontic.{Evals, Handover, Repo}
  alias Ontic.Evals.Slide

  setup :clean_secrets

  setup do
    s = seed!()
    Ontic.BackfillHelper.questions!(s.triage, 10)
    {f, [s1]} = fact!(s.triage, "poller every 30 seconds", ["S1"])
    accept_all!(s.triage, [s1])
    {:ok, triage: s.triage, fact: f, source: s1}
  end

  defp claude!(t, f, s1, overrides) do
    run = run!(t, :claude)

    for n <- 1..10 do
      attrs =
        Map.get(overrides, n, %{
          cited_refs: [f.ref],
          cited_source_ids: [s1],
          grade: :right,
          graded_by: :owner
        })

      answer!(run, n, attrs)
    end

    run
  end

  defp graded!(t, harness, f, s1, overrides \\ %{}) do
    run = run!(t, harness)

    for n <- 1..10 do
      pass = %{
        cited_refs: [f.ref],
        cited_source_ids: [s1],
        grader_grade: :pass,
        grade: :pass,
        graded_by: :grader
      }

      answer!(run, n, Map.get(overrides, n, pass))
    end

    run
  end

  defp passing!(%{triage: t, fact: f, source: s1}, claude_overrides \\ %{}) do
    claude!(t, f, s1, claude_overrides)
    graded!(t, :codex, f, s1)

    graded!(t, :antigravity, f, s1, %{
      6 => %{cited_refs: [], grader_grade: :fail, grade: :right, graded_by: :owner}
    })
  end

  @tag spec: "ontic.evals.grading_verdict"
  @tag spec: "ontic.evals.scn.verdict_passes_with_grok_slide"
  @tag spec: "ontic.evals.scn.slide_only_for_grok"
  @tag spec: "ontic.evals.scn.missed_question_reopens"
  test "passes with Grok slide only, refuses non-Grok slide, and reopens on a missed question",
       ctx do
    assert {:error, {:refused, "Only Grok can slide. Antigravity must pass."}} =
             Evals.record_slide(:owner, ctx.triage, :antigravity)

    assert Repo.aggregate(Slide, :count) == 0

    passing!(ctx)
    assert {:fail, [grok: :no_run]} = Evals.verdict(ctx.triage)

    {:ok, %Slide{harness: :grok}} = Evals.record_slide(:owner, ctx.triage, :grok)
    assert Evals.verdict(ctx.triage) == {:pass, []}

    {:ok, _} =
      Ontic.Ledger.transact(:owner, "Added a missed question", fn _ ->
        {:ok,
         Repo.insert!(%Ontic.Evals.Question{
           project_id: ctx.triage.id,
           text: "Missed?",
           missed: true
         })}
      end)

    assert length(Evals.questions(ctx.triage, :acceptance)) == 11
    assert map_size(Handover.questions(ctx.triage)) == 10
    assert Evals.verdict(ctx.triage) == {:fail, [claude: 11, codex: 11, antigravity: 11]}
  end

  @tag spec: "ontic.evals.grading_verdict"
  @tag spec: "ontic.evals.scn.verdict_fails_uncited_claude"
  test "a Claude answer marked Right with no cited ref keeps it from passing", ctx do
    {:ok, _} = Evals.record_slide(:owner, ctx.triage, :grok)
    passing!(ctx, %{8 => %{cited_refs: [], grade: :right, graded_by: :owner}})

    assert Evals.verdict(ctx.triage) == {:fail, [claude: 8]}

    assert OnticWeb.ProjectLive.Acceptance.verdict_line(claude: 8) ==
             "Claude has no passing answer to question 8."
  end

  describe "rehearsal first" do
    setup ctx do
      board = Ontic.TestTmp.dir!("boards")
      Ontic.ToolsHelpers.put_env(Ontic.Bw, boards: [board])

      {:ok, _} =
        Evals.save_rehearsal({:system, :test}, ctx.triage, [
          %{text: "What did ont-7 change?", board: board, ticket: "ont-7"},
          %{text: "Who filed ont-8?", board: board, ticket: "ont-8"},
          %{text: "Is ont-9 closed?", board: board, ticket: "ont-9"}
        ])

      :ok
    end

    defp rehearsal!(t, harness, finished_at, attrs \\ %{}) do
      run =
        run!(t, harness, %{set: :rehearsal, started_at: finished_at, finished_at: finished_at})

      for n <- 1..3 do
        base =
          if harness == :claude,
            do: %{cited_refs: ["f-x"], grade: :right, graded_by: :owner},
            else: %{cited_refs: ["f-x"], grader_grade: :pass, grade: :pass, graded_by: :grader}

        answer!(run, n, Map.merge(base, Map.get(attrs, n, %{})))
      end

      run
    end

    @tag spec: "ontic.evals.rehearsal_first_per_harness"
    @tag spec: "ontic.evals.scn.rehearsal_before_acceptance"
    test "each harness needs a passing rehearsal finished before its first acceptance run", %{
      triage: t
    } do
      early = ~U[2026-12-05 09:00:00.000000Z]

      rehearsal!(t, :claude, early)
      rehearsal!(t, :codex, early)
      # An answer with no cited ref, or one that did not pass, does not count.
      rehearsal!(t, :antigravity, early, %{2 => %{cited_refs: []}})
      rehearsal!(t, :antigravity, early, %{3 => %{grader_grade: :fail, grade: :fail}})
      run!(t, :claude, %{started_at: ~U[2026-12-05 10:00:00.000000Z]})
      assert {:fail, [:antigravity, :grok]} = Evals.rehearsal_first(t)

      rehearsal!(t, :antigravity, early)
      {:ok, _} = Evals.record_slide(:owner, t, :grok)
      assert :ok = Evals.rehearsal_first(t)

      # A rehearsal that finished after Codex's first acceptance run is too late.
      run!(t, :codex, %{started_at: ~U[2026-12-05 08:00:00.000000Z]})
      assert {:fail, [:codex]} = Evals.rehearsal_first(t)
    end
  end
end
