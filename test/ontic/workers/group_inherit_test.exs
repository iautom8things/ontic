Code.require_file("helpers.exs", __DIR__)

defmodule Ontic.Workers.GroupInheritTest do
  # A worker an agent starts joins the group its starter sits in
  # (ontic.workers.group_inherit), on the fake harness and the fake git.
  use Ontic.RuntimeCase, async: true

  @moduletag :workers

  import Ontic.WorkersHelpers

  alias Ontic.{Repo, ThreadGroups}
  alias Ontic.Repos.Catalog
  alias Ontic.ThreadGroups.Member
  alias Ontic.Workers.Worker

  setup %{seeded: s} do
    owner = self()
    on_exit(fn -> Catalog.reset_owner!(owner) end)
    %{session: pm, bearer: bearer} = caller!(s.pm)
    {:ok, pm: pm, bearer: bearer}
  end

  @tag spec: "ontic.workers.group_inherit"
  @tag spec: "ontic.thread_groups.inherit"
  @tag spec: "ontic.thread_groups.scn.worker_joins_starter"
  test "a grouped PM's worker starts inside the PM's group", %{seeded: s, bearer: bearer} do
    ref = "bw-tg#{System.unique_integer([:positive])}"
    boards!(%{"triage" => [project: "triage", tickets: [ref]]})
    {:ok, group} = ThreadGroups.create("Retry work", [{:agent, s.pm.id}])

    answer = start_worker!(bearer, ref)
    assert answer["status"] == "running"

    member = Repo.get_by!(Member, ticket_ref: ref)
    worker = Repo.get_by!(Worker, ticket_ref: ref)
    assert member.group_id == group.id
    # The membership is written with the worker's row, before its session.
    assert DateTime.compare(member.inserted_at, worker.started_at) == :lt
    assert ThreadGroups.index().by_slug[ref] == group.id
  end
end
