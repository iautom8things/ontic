Code.require_file("helpers.exs", __DIR__)

defmodule Ontic.Workers.EffortTest do
  # workers.start with an effort (ontic.workers.effort), on the fake harness and git.
  # async: false -- contends on shared worker ticket_ref unique index
  use Ontic.RuntimeCase, async: false

  @moduletag :workers
  @moduletag spec: "ontic.workers.effort"

  import Ontic.WorkersHelpers

  alias Ontic.{Agents, Repo, Runtime, Workers}
  alias Ontic.Sessions.Session

  setup %{seeded: s} do
    boards!(%{"triage" => [project: "triage", tickets: ~w(bw-ef1 bw-ef2)]})
    template!(%{harness: :claude, model: "opus", effort: :low})
    %{bearer: bearer} = caller!(s.pm)
    {:ok, bearer: bearer}
  end

  defp effort(id), do: Repo.get!(Session, id).effort

  defp ended!(id) do
    :ok = Runtime.end_session(id)
    assert eventually(fn -> Runtime.whereis(id) == nil end)
    Repo.get!(Session, id)
  end

  test "a worker runs at the effort its start names, and else at the template's", %{
    bearer: bearer
  } do
    answer = start_worker!(bearer, "bw-ef1", %{"effort" => "high"})
    assert answer["effort"] == "high"
    assert effort(answer["session_id"]) == :high
    launch = :sys.get_state(Runtime.whereis(answer["session_id"])).launch
    assert ["--effort", "high"] in Enum.chunk_every(launch.argv, 2, 1)
    assert [%{effort: "high"}] = Workers.status("bw-ef1")
    assert Agents.current_version(Agents.get("worker")).effort == :low

    answer = start_worker!(bearer, "bw-ef2")
    refute Map.has_key?(answer, "effort")
    assert effort(answer["session_id"]) == :low
    assert worker!("bw-ef2").effort == nil
  end

  test "one that the worker's model does not take is refused before anything is made", %{
    bearer: bearer
  } do
    refused = fn args ->
      args = Map.put(args, "ticket_ref", "bw-ef1")
      assert {:tool_error, why} = call!(bearer, "workers.start", args)
      why
    end

    # The template's model, and the first one of the harness that the call names.
    assert refused.(%{"effort" => "ultra"}) ==
             "Claude Opus has no effort level ultra. It takes low, medium, high, xhigh or max."

    assert refused.(%{"effort" => "max", "harness" => "antigravity"}) =~
             "has no effort level max. It takes "

    assert Workers.get("bw-ef1") == nil
    assert Repo.all(from s in Session, where: s.kind == :worker) == []
  end

  test "it stays through a resume, a full context and a Retry, named or the template's", %{
    bearer: bearer
  } do
    for {ref, args, level} <- [
          {"bw-ef1", %{"effort" => "high"}, :high},
          {"bw-ef2", %{}, :low}
        ] do
      first = start_worker!(bearer, ref, args)["session_id"]
      follow_idle!(first)
      assert {:ok, resumed} = first |> ended!() |> Runtime.resume_for_message()
      assert effort(resumed) == level

      assert {:ok, %{next_session_id: next}} =
               Runtime.rotate_session(resumed, trigger: :context_exhausted, prewarm: true)

      assert next not in [first, resumed]
      assert effort(next) == level

      ended!(next)
      assert {:ok, %{session_id: again}} = Workers.retry(Workers.owner(), ref)
      assert again != next
      assert effort(again) == level
      ended!(again)
    end

    # A Retry on a harness that has no such level takes the template's.
    {:ok, _} = Workers.start(Workers.owner(), "bw-ef1", effort: "max")
    ended!(worker!("bw-ef1").session_id)
    assert {:ok, _} = Workers.retry(Workers.owner(), "bw-ef1", harness: :antigravity)
    assert worker!("bw-ef1").effort == nil
    assert effort(worker!("bw-ef1").session_id) == :low
  end

  test "a new session after a full context keeps the harness, model and login of the worker", %{
    bearer: bearer
  } do
    args = %{"harness" => "codex", "effort" => "ultra"}
    first = start_worker!(bearer, "bw-ef1", args)["session_id"]
    follow_idle!(first)
    picks = &Map.take(Repo.get!(Session, &1), [:harness, :model, :profile, :effort])
    assert %{harness: :codex, effort: :ultra} = picks.(first)

    assert {:ok, %{next_session_id: next}} =
             Runtime.rotate_session(first, trigger: :context_exhausted, prewarm: true)

    assert picks.(next) == picks.(first)
  end

  test "a queued start keeps it, and says so when its model takes it no more" do
    cap!(0)
    owner = Workers.owner()
    assert {:ok, %{status: "queued"}} = Workers.start(owner, "bw-ef1", effort: "max")
    assert {:ok, _} = Workers.start_now(:owner, "bw-ef1")
    assert effort(worker!("bw-ef1").session_id) == :max

    # Its harness is another one than when it began to wait.
    insert_worker!(%{
      ticket_ref: "bw-ef2",
      repo: "/tmp/x",
      status: :queued,
      harness: :antigravity,
      effort: "max"
    })

    assert {:error, why} = Workers.start_now(:owner, "bw-ef2")
    assert why =~ "has no effort level max. It takes "
    assert %{status: :failed, worktree: nil} = worker!("bw-ef2")
  end
end
