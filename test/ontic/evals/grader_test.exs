defmodule Ontic.Evals.GraderTest do
  # The code grader's pinned rule (ontic.evals.grader_rule), as an example
  # table over citation lists. It reads no clock, no database and no model,
  # so the table runs async and any HTTP call raises (config/test.exs routes
  # Req to a stub that has none).
  use ExUnit.Case, async: true

  @moduletag :evals

  alias Ontic.Evals.Grader

  defp answer(cited, unserved \\ []), do: %{cited_source_ids: cited, unserved_refs: unserved}

  @tag spec: "ontic.evals.grader_rule"
  @tag spec: "ontic.evals.scn.grader_all_accepted_passes"
  @tag spec: "ontic.evals.scn.grader_long_answer_passes"
  test "every accepted source cited passes deterministically, including long answers" do
    first = Grader.grade(["S1", "S2"], answer(["S1", "S2"]))
    second = Grader.grade(["S1", "S2"], answer(["S1", "S2"]))

    assert first == %{
             grade: :pass,
             reason: nil,
             missing: [],
             unserved: [],
             unknown: [],
             precision: 1.0
           }

    assert first == second

    cited = ["S1" | for(n <- 2..20, do: "S#{n}")]
    assert %{grade: :pass} = Grader.grade(["S1"], answer(cited))

    assert %{grade: :pass, precision: 0.25} =
             Grader.grade(["S1"], answer(["S1", "S2", "S3", "S4"]))
  end

  @tag spec: "ontic.evals.grader_rule"
  @tag spec: "ontic.evals.scn.grader_missing_source_fails"
  @tag spec: "ontic.evals.scn.grader_no_accepted_fails"
  test "missing accepted sources fail and are named, and empty accepted lists fail with no_accepted_sources" do
    assert %{grade: :fail, missing: ["S2"], unserved: []} =
             Grader.grade(["S1", "S2"], answer(["S1"]))

    assert %{grade: :fail, reason: :no_accepted_sources} = Grader.grade([], answer(["S1"]))
    assert %{grade: :fail, reason: :no_accepted_sources} = Grader.grade(nil, answer(["S1"]))
  end

  @tag spec: "ontic.evals.grader_rule"
  @tag spec: "ontic.evals.scn.grader_unserved_ref_fails"
  test "an unserved ref fails the answer and is named, even with every source cited" do
    assert %{grade: :fail, missing: [], unserved: ["f-3p8w2ka"]} =
             Grader.grade(["S1"], answer(["S1"], ["f-3p8w2ka"]))
  end

  @tag spec: "ontic.evals.grader_rule"
  @tag spec: "ontic.evals.scn.grader_unknown_ref_ignored"
  @tag spec: "ontic.evals.scn.grader_only_unknown_fails"
  test "unknown refs fail with unknown_refs, naming missing sources when none are cited" do
    unknown = ["f-zz0zz0q", "f-zz0zz0q"]

    assert %{grade: :fail, reason: :unknown_refs, unknown: ["f-zz0zz0q"], missing: []} =
             Grader.grade(["S1"], Map.put(answer(["S1"]), :unknown_refs, unknown))

    assert %{grade: :fail, reason: :unknown_refs, missing: ["S1"], precision: +0.0} =
             Grader.grade(["S1"], Map.put(answer([]), :unknown_refs, ["f-zz0zz0q"]))
  end
end
