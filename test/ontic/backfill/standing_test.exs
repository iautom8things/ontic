Code.require_file("backfill_helper.exs", __DIR__)

defmodule Ontic.Backfill.StandingTest do
  use Ontic.DataCase, async: true

  @moduletag :backfill

  import Ontic.BackfillHelper
  import Ontic.ToolsHelpers, only: [clean_secrets: 1, ctx: 1, seed!: 0, session!: 2]

  alias Ontic.{Ontology, Projects, Repo, Tools}
  alias Ontic.Backfill.{Merge, Run}
  alias Ontic.Ontology.{Conflict, Fact, FactSource}

  @slot %{"subject" => "Support triage", "subject_kind" => "project", "predicate" => "status"}
  @standing "Idle since 2026-09-09 22:26 UTC"
  @since ~U[2026-09-09 22:26:00.000000Z]
  @later ~U[2026-11-20 10:00:00Z]
  @empty %{standing: [], proposed: []}

  setup :clean_secrets
  setup do: seed!()

  @tag spec: "ontic.backfill.extractor_sees_standing_values"
  test "reads the standing status and distinct pending values from this run", seeded do
    previous = put_standing!()
    {session, chunk} = running_chunk!(seeded)
    other = chunk!(Repo.get!(Run, chunk.run_id), :archive, 2, [{uuid(2), @later}])
    unrelated = chunk!(previous, :archive, 3, [{uuid(3), @later}])

    candidate!(other, uuid(2),
      subject: " CASE  TRIAGE ",
      subject_kind: " PROJECT ",
      predicate: "status",
      value: "Live"
    )

    candidate!(other, uuid(2), predicate: "status", value: String.upcase(@standing))
    candidate!(unrelated, uuid(3), predicate: "status", value: "Blocked")
    candidate!(chunk, uuid(1), predicate: "status", value: "Live")
    candidate!(chunk, uuid(1), predicate: "status", value: "Blocked on review")

    assert {:ok,
            %{
              standing: [%{value: @standing, valid_from: "2026-09-09T22:26:00.000000Z"}],
              proposed: [%{value: "Blocked on review"}, %{value: "Live"}]
            }} =
             Tools.call(ctx(session), "candidates.standing", %{
               @slot
               | "subject" => "  support TRIAGE ",
                 "subject_kind" => " Project "
             })
  end

  @tag spec: "ontic.backfill.extractor_sees_standing_values"
  test "a work run sees neither facts nor proposed values for a personal node", seeded do
    {:ok, personal} = Projects.create(:owner, %{name: "Personal notes", domain: :personal})

    {:ok, _} =
      Ontology.assert(:owner, %{
        subject_id: personal.node_id,
        project_id: personal.id,
        predicate: "status",
        value: "Idle"
      })

    {session, chunk} = running_chunk!(seeded)
    candidate!(chunk, uuid(1), subject: personal.name, predicate: "status", value: "Live")

    assert {:ok, @empty} =
             Tools.call(ctx(session), "candidates.standing", %{@slot | "subject" => personal.name})
  end

  @tag spec: "ontic.backfill.extractor_sees_standing_values"
  @tag spec: "ontic.backfill.scn.standing_paraphrase_folds"
  test "an extractor can fold a paraphrase into an earlier run's status", seeded do
    put_standing!()
    {session, chunk} = running_chunk!(seeded)
    context = ctx(session)

    assert {:ok, %{standing: [%{value: value}], proposed: []}} =
             Tools.call(context, "candidates.standing", @slot)

    assert value == @standing

    assert {:ok, _} =
             Tools.call(
               context,
               "candidates.propose",
               Map.merge(@slot, %{
                 "value" => "Idle since Sep 9, about 1,700 suggestions",
                 "equivalent_to" => [value],
                 "from" => uuid(1)
               })
             )

    status!(chunk, :done)
    assert {:ok, _} = Merge.run(Repo.get!(Run, chunk.run_id))

    assert [%Fact{id: id, status: :current, value_text: @standing}] =
             Repo.all(
               from f in Fact,
                 where: f.subject_id == ^seeded.triage.node_id and f.predicate == "status"
             )

    assert Repo.aggregate(from(s in FactSource, where: s.fact_id == ^id), :count) == 2
    assert Repo.aggregate(Conflict, :count) == 0
  end

  @tag spec: "ontic.backfill.decision_records_extracted"
  @tag spec: "ontic.ontology.req.decision_records"
  test "a decision's record lands, and an agent-sent message only adds a note", seeded do
    {session, chunk} = running_chunk!(seeded)
    context = ctx(session)
    name = "Queue in Postgres #{System.unique_integer([:positive])}"

    propose = fn predicate, value, extra ->
      assert {:ok, _} =
               Tools.call(
                 context,
                 "candidates.propose",
                 Map.merge(
                   %{
                     "subject" => name,
                     "subject_kind" => "decision",
                     "predicate" => predicate,
                     "value" => value,
                     "from" => uuid(1)
                   },
                   extra
                 )
               )
    end

    propose.("decided_by", "Ana Diaz", %{"object_kind" => "person", "sent_by_agent" => true})
    propose.("because", "One store to back up", %{})
    propose.("supersedes", "Queue in Redis", %{"object_kind" => "decision"})
    # A single-valued fact written by replacing the one before it.
    propose.("status", "proposed", %{"valid_from" => "2026-10-01T00:00:00Z"})
    propose.("status", "agreed", %{"sent_by_agent" => true})

    status!(chunk, :done)
    assert {:ok, %{skipped: 0}} = Merge.run(Repo.get!(Run, chunk.run_id))

    facts =
      from(f in Fact, join: n in assoc(f, :subject), where: n.name == ^name)
      |> Repo.all()
      |> Repo.preload(:object_node)

    note = %{"note" => "An agent sent a source message for a person"}

    assert [
             {"because", "One store to back up", :current, %{}},
             {"decided_by", "Ana Diaz", :current, ^note},
             {"status", "agreed", :current, ^note},
             {"status", "proposed", :replaced, %{}},
             {"supersedes", "Queue in Redis", :current, %{}}
           ] =
             facts
             |> Enum.map(
               &{&1.predicate, (&1.object_node && &1.object_node.name) || &1.value_text,
                &1.status, &1.qualifiers}
             )
             |> Enum.sort()

    assert Enum.all?(facts, &(&1.review == :unreviewed))
    assert Repo.aggregate(Conflict, :count) == 0
  end

  defp put_standing! do
    {:ok, project} = Projects.create(:owner, %{name: "Earlier backfill", domain: :work})
    run = run!(project)
    chunk = chunk!(run, :archive, 1, [{uuid(10), @since}])
    candidate!(chunk, uuid(10), predicate: "status", value: @standing)
    status!(chunk, :done)
    assert {:ok, %{created: 1}} = Merge.run(run)
    run
  end

  defp running_chunk!(%{extractor: extractor, triage: project}) do
    session = session!(extractor, kind: :extractor, project_id: project.id)
    chunk = chunk!(run!(project), :archive, 1, [{uuid(1), @later}], session_id: session.id)
    {session, chunk}
  end
end
