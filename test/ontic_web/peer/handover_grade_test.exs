Code.require_file("../../ontic/backfill/backfill_helper.exs", __DIR__)
Code.require_file("../../ontic/evals/evals_helper.exs", __DIR__)

defmodule OnticWeb.Peer.HandoverGradeTest do
  # The acceptance runs a linked machine reads and grades.
  # async: false -- a run settles and opens attention items, which other tests list
  use OnticWeb.ConnCase, async: false

  @moduletag :evals

  import Ontic.EvalsHelper

  alias Ontic.{BackfillHelper, Projects, Repo}
  alias Ontic.Evals.Answer
  alias OnticWeb.Peer.HandoverController

  @moduletag spec: "ontic.web.project.req.linked_handover"

  setup do
    %{project: project!("pier"), other: project!("quay")}
  end

  defp project!(name) do
    {:ok, project} =
      Projects.create(:owner, %{
        slug: "#{name}-#{System.unique_integer([:positive])}",
        name: name,
        domain: :work,
        handover_from: "the old desk"
      })

    BackfillHelper.questions!(project, 10)
    project
  end

  defp call(action, project, params \\ %{}) do
    conn = build_conn() |> assign(:peer_domains, [:work]) |> assign(:peer_name, "annex")
    conn = apply(HandoverController, action, [conn, Map.put(params, "slug", project.slug)])
    {conn.status, Jason.decode!(conn.resp_body)}
  end

  defp claude(state), do: Enum.find(state["acceptance"]["runs"], &(&1["harness"] == "claude"))

  test "a run and its answers are told, and a mark is kept", %{project: project} do
    {fact, _sources} = fact!(project, "opens the lock")
    run = run!(project, :claude)
    answer = answer!(run, 1, %{cited_refs: [fact.ref]})

    {200, state} = call(:show, project)
    assert %{"state" => "done", "word" => "1 to grade", "answers" => [told]} = claude(state)
    assert %{"mark" => nil, "text" => nil, "cited" => [label]} = told
    assert told["no_text"] == "The harness no longer holds this answer."
    assert label != fact.ref
    assert %{"state" => _, "text" => _} = state["acceptance"]["facts"][fact.ref]

    mark = %{"step" => "mark", "answer" => answer.id, "mark" => "right"}
    assert {200, state} = call(:create, project, mark)
    assert %{"word" => "1 right", "answers" => [%{"mark" => "right"}]} = claude(state)
  end

  test "an answer of another project is not marked", %{project: project, other: other} do
    answer = other |> run!(:claude) |> answer!(1)
    mark = %{"step" => "mark", "answer" => answer.id, "mark" => "right"}

    assert {422, %{"error" => "Your Right or Wrong mark did not save." <> _}} =
             call(:create, project, mark)

    refute Answer.marked?(Repo.get!(Answer, answer.id))
  end

  test "a run that cannot start says why", %{project: project} do
    assert {422, %{"error" => why}} =
             call(:create, project, %{"step" => "run", "harness" => "claude"})

    assert why =~ ~r/\.$/
    assert {422, _} = call(:create, project, %{"step" => "run", "harness" => "abacus"})
  end
end
