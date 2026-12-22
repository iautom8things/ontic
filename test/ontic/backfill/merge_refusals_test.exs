Code.require_file("backfill_helper.exs", __DIR__)

defmodule Ontic.Backfill.MergeRefusalsTest do
  # The merge skips what the link kind's rules refuse
  # (ontic.backfill.merge_skips_refused_links), with a note naming the rule.
  use Ontic.DataCase, async: true

  @moduletag :backfill

  import Ontic.BackfillHelper
  import Ontic.ToolsHelpers, only: [clean_secrets: 1]

  alias Ontic.{Ledger, Repo}
  alias Ontic.Backfill.{Candidate, Merge}
  alias Ontic.Ontology.LinkKind

  setup :clean_secrets

  setup do
    %{triage: triage} = fresh_project!()

    {:ok, _} =
      Ledger.transact({:system, :test}, "Added a number link kind", fn _ ->
        {:ok,
         Repo.insert!(%LinkKind{
           key: "points",
           label: "points",
           object: :value,
           cardinality: :one,
           status: :approved,
           value_type: :number
         })}
      end)

    %{run: run!(triage)}
  end

  defp blocked!(chunk, from, subject, object) do
    candidate!(chunk, from,
      subject: subject,
      subject_kind: "ticket",
      predicate: "blocked_by",
      value: object,
      object_kind: "ticket"
    )
  end

  @tag spec: "ontic.backfill.merge_skips_refused_links"
  test "a loop, a link to itself and a misfit value skip with their notes", %{run: run} do
    at = ~U[2026-11-20 00:00:00Z]
    chunk = chunk!(run, :archive, 1, Enum.map(1..5, &{uuid(&1), at}))

    loop = [blocked!(chunk, uuid(1), "CP-1", "CP-2"), blocked!(chunk, uuid(2), "CP-2", "CP-1")]
    self_link = blocked!(chunk, uuid(3), "CP-3", "CP-3")
    misfit = candidate!(chunk, uuid(4), predicate: "points", value: "a lot")
    fits = candidate!(chunk, uuid(5), predicate: "status", value: "on track")

    status!(chunk, :done)
    {:ok, stats} = Merge.run(Repo.reload!(run))
    assert %{skipped: 3} = stats

    notes = fn candidates -> Enum.map(candidates, &Repo.reload!(&1).note) end

    assert Enum.sort(notes.(loop)) ==
             Enum.sort([
               nil,
               "it would close a loop of blocked by links, which blocked_by refuses"
             ])

    assert notes.([self_link, misfit]) == [
             "it would link a node to itself, which blocked_by refuses",
             ~s(points holds a number value, and "a lot" is not one)
           ]

    assert %Candidate{status: :merged} = Repo.reload!(fits)
  end
end
