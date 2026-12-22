Code.require_file("../backfill/backfill_helper.exs", __DIR__)
Code.require_file("evals_helper.exs", __DIR__)

defmodule Ontic.Evals.MarksTest do
  # Citation capture and the owner's marks (ontic.evals): the three lists an
  # answer's markers sort into, Right and Wrong through the ledger, accepted
  # sources copied from Claude answers only, a mark that overrides the
  # grader, and the grade_run item settling on the last mark.
  use Ontic.DataCase, async: true

  @moduletag :evals

  import Ontic.EvalsHelper
  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2, clean_secrets: 1]

  alias Ontic.{Evals, Pending, Repo}
  alias Ontic.Evals.{Answer, Run}
  alias Ontic.Ledger.Change
  alias Ontic.Ontology.Ref

  setup :clean_secrets

  setup do
    s = seed!()
    Ontic.BackfillHelper.questions!(s.triage, 10)
    {:ok, s: s, triage: s.triage}
  end

  defp changes_for(answer) do
    Repo.all(
      from c in Change,
        join: r in "change_rows",
        on: r.change_id == c.id,
        where: r.table_name == "eval_answers" and r.row_id == ^answer.id,
        order_by: [asc: r.at],
        select: c
    )
  end

  describe "citation capture" do
    @tag spec: "ontic.evals.citations_served_only"
    @tag spec: "ontic.evals.scn.markers_sorted"
    test "markers sort into cited, unserved and unknown, and the row keeps no text", %{
      s: s,
      triage: t
    } do
      {f1, [s1]} = fact!(t, "poller every 30 seconds", ["S1"])
      {f2, _} = fact!(t, "poller owner Zuri")
      {f3, _} = fact!(t, "poller moved")
      unknown = Ref.generate()

      e1 = session!(s.pm, %{kind: :eval, turn: 4})
      serve!(e1.id, 4, [f1.ref, f2.ref])
      serve!(e1.id, 2, [f3.ref])

      run = run!(t, :claude, %{session_id: e1.id, status: :running})
      refs = [f1.ref, f3.ref, unknown]

      assert Ontic.Evals.Citations.sort(e1.id, 4, refs) == %{
               cited_refs: [f1.ref],
               cited_source_ids: [s1],
               unserved_refs: [f3.ref],
               unknown_refs: [unknown]
             }

      answer = Evals.record!(run, 4, 4, refs)

      assert %Answer{
               cited_refs: [cited],
               cited_source_ids: [^s1],
               unserved_refs: [unserved],
               unknown_refs: [^unknown],
               session_id: session_id,
               turn: 4,
               grade: nil
             } = answer

      assert {cited, unserved, session_id} == {f1.ref, f3.ref, e1.id}

      # Refs, ids, numbers and grades only: no column holds an answer's text.
      texts =
        for field <- Answer.__schema__(:fields),
            value = Map.get(answer, field),
            is_binary(value),
            do: value

      assert Enum.all?(texts, &(Ecto.UUID.cast(&1) != :error or &1 in [cited, unserved, unknown]))
    end
  end

  describe "marks on a Claude answer" do
    setup %{triage: t} do
      {f1, [s1]} = fact!(t, "poller every 30 seconds", ["S1"])
      {f2, s23} = fact!(t, "poller owner Zuri", ["S2", "S3"])
      run = run!(t, :claude)

      answers =
        for n <- 1..10,
            do: answer!(run, n, %{cited_refs: [f1.ref, f2.ref], cited_source_ids: [s1 | s23]})

      %{run: run, answers: answers, sources: [s1 | s23]}
    end

    @tag spec: "ontic.evals.claude_graded_by_owner"
    @tag spec: "ontic.evals.scn.claude_mark_through_ledger"
    @tag spec: "ontic.evals.accept_copies_sources"
    @tag spec: "ontic.evals.scn.right_copies_sources"
    @tag spec: "ontic.evals.scn.right_then_wrong_empties"
    @tag spec: "ontic.evals.scn.wrong_copies_nothing"
    test "The owner's marks record ledger changes, copy or clear accepted sources, and Wrong on another run keeps them",
         %{triage: t, answers: answers, sources: sources} do
      a3 = Enum.at(answers, 2)
      assert {:error, :owner_only} = Evals.mark({:system, :test}, a3.id, :right)
      {:ok, _} = Evals.mark(:owner, a3.id, :right)

      q3 = question_of(a3)
      assert q3.accepted_source_ids == sources
      assert q3.accepted_answer_id == a3.id

      [change] = Enum.filter(changes_for(a3), &(&1.actor_kind == :owner))

      assert Repo.exists?(
               from r in "change_rows",
                 where:
                   r.change_id == type(^change.id, :binary_id) and
                     r.table_name == "eval_questions" and
                     r.row_id == ^q3.id
             )

      {:ok, _} = Evals.mark(:owner, a3.id, :wrong)
      assert %{accepted_source_ids: [], accepted_answer_id: nil} = question_of(a3)
      assert %Answer{grade: :wrong, graded_by: :owner} = Repo.reload!(a3)
      assert length(Enum.filter(changes_for(a3), &(&1.actor_kind == :owner))) == 2

      {:ok, _} = Evals.mark(:owner, Enum.at(answers, 4).id, :right)
      accepted = question_of(Enum.at(answers, 4)).accepted_source_ids
      {f5, _} = fact!(t, "poller paused", ["S5"])
      a5 = answer!(run!(t, :claude), 5, %{cited_refs: [f5.ref]})
      {:ok, _} = Evals.mark(:owner, a5.id, :wrong)
      assert question_of(a5).accepted_source_ids == accepted
    end

    @tag spec: "ontic.evals.grade_run_item"
    @tag spec: "ontic.evals.scn.grade_item_settles"
    @tag spec: "ontic.evals.scn.newer_run_settles_item"
    test "the grade_run item settles on the last mark, and a newer run settles an older open item",
         %{triage: t, run: run, answers: answers} do
      running = fn r ->
        system!(fn -> r |> Ecto.Changeset.change(status: :running) |> Repo.update!() end)
      end

      run = Evals.done!(running.(run))
      [item] = Pending.open_for(:grade_run, "run_id", run.id)

      for a <- Enum.take(answers, 9), do: {:ok, _} = Evals.mark(:owner, a.id, :right)
      assert Pending.get(item.id).status == :open

      {:ok, _} = Evals.mark(:owner, List.last(answers).id, :wrong)
      assert %{status: :settled, receipt: "Graded: 9 of 10 Right."} = Pending.get(item.id)

      older = Evals.done!(running.(run!(t, :claude)))
      [old_item] = Pending.open_for(:grade_run, "run_id", older.id)

      later = Evals.done!(running.(run!(t, :claude)))

      assert %{status: :settled, receipt: "Replaced by a newer Claude run."} =
               Pending.get(old_item.id)

      assert [open_item] = Pending.open_for(:grade_run, "project_id", t.id)
      assert open_item.refs["run_id"] == later.id
    end
  end

  @tag spec: "ontic.evals.override_grader"
  @tag spec: "ontic.evals.scn.override_grader_pass"
  test "The owner's mark on a Codex answer replaces the grader's pass and copies nothing", %{
    triage: t
  } do
    {f1, [s1]} = fact!(t, "poller every 30 seconds", ["S1"])
    accept_all!(t, [s1])
    run = run!(t, :codex)

    answers =
      for n <- 1..10 do
        answer!(run, n, %{
          cited_refs: [f1.ref],
          cited_source_ids: [s1],
          grader_grade: :pass,
          grade: :pass,
          graded_by: :grader
        })
      end

    a5 = Enum.at(answers, 4)
    {:ok, _} = Evals.mark(:owner, a5.id, :wrong)

    assert %Answer{grade: :wrong, graded_by: :owner, grader_grade: :pass} = Repo.reload!(a5)
    answers = Map.fetch!(Evals.answers([run.id]), run.id)
    assert Evals.passing(answers) == 9
    assert Enum.count(answers, &Answer.passing?/1) == 9
    assert Enum.filter(answers, &Answer.marked?/1) |> Enum.map(& &1.position) == [5]
    assert Run.total(run) == 10
    assert question_of(a5).accepted_source_ids == [s1]
    assert %Run{harness: :codex} = Repo.get!(Run, run.id)
  end
end
