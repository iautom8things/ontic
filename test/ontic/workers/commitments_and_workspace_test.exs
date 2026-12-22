Code.require_file("helpers.exs", __DIR__)

defmodule Ontic.Workers.CommitmentsAndWorkspaceTest do
  use Ontic.RuntimeCase, async: true

  @moduletag :workers

  import Ontic.WorkersHelpers, only: []

  alias Ontic.{FakeHarness, Projects, Repo, Threads, Tools}
  alias Ontic.Bw.Store
  alias Ontic.Sessions.Session
  alias Ontic.Threads.PMPilot
  alias Ontic.Tools.Context
  alias Ontic.Workers.{Commitment, Proposal}

  defp fresh_project_with_pm!(name_prefix) do
    u = System.unique_integer([:positive])
    dir = Ontic.TestTmp.board!(Path.join(Ontic.TestTmp.dir!("ws"), "#{name_prefix}-#{u}"))

    {:ok, project} =
      Projects.create(:owner, %{
        name: "#{name_prefix} #{u}",
        slug: "#{String.downcase(name_prefix)}-#{u}",
        domain: :work,
        workdir: dir
      })

    {:ok, pm} = Ontic.Projects.Lead.ensure(:owner, project)
    {:ok, sha} = Ontic.Bw.Boards.head_sha(dir)
    {:ok, _} = Ontic.Bw.add_board_path(:owner, dir, :work, watch_on_home: false)
    {Repo.reload!(project), pm, dir, sha}
  end

  @tag spec: "ontic.workers.req.pm_handoffs"
  @tag spec: "ontic.runtime.session.req.project_threads"
  test "PM workspace works across multiple projects simultaneously without a single UUID file" do
    {cedar, cedar_pm, cedar_board, cedar_sha} = fresh_project_with_pm!("Cedar")
    {birch, birch_pm, birch_board, birch_sha} = fresh_project_with_pm!("Birch")

    assert PMPilot.enabled?(cedar.id)
    assert PMPilot.enabled?(birch.id)
    assert PMPilot.any_enabled?()
    assert PMPilot.project_id() == :all
    assert PMPilot.workspace_project(cedar.id).id == cedar.id
    assert Enum.any?(PMPilot.enabled_projects(), &(&1.id == cedar.id))
    refute function_exported?(PMPilot, :pilot_enabled?, 1)
    refute function_exported?(PMPilot, :enable!, 1)
    refute function_exported?(PMPilot, :disable!, 0)
    assert Commitment.lead?(cedar_pm.id)
    assert Commitment.lead?(birch_pm.id)

    Store.put_for_test(%{path: cedar_board, domain: :work, sha: cedar_sha}, [
      %{"id" => "atl-1", "title" => "Fix upload", "status" => "open", "description" => "Desc A"}
    ])

    Store.put_for_test(%{path: birch_board, domain: :work, sha: birch_sha}, [
      %{"id" => "arg-1", "title" => "Fix sync", "status" => "open", "description" => "Desc B"}
    ])

    cedar_sid = start!(cedar_pm)
    birch_sid = start!(birch_pm)
    cedar_ctx = Context.for_session(Repo.get!(Session, cedar_sid))
    birch_ctx = Context.for_session(Repo.get!(Session, birch_sid))

    assert {:ok, %{proposal: p1}} = Proposal.offer(cedar_ctx, "atl-1", "Ship upload fix")
    assert {:ok, %{proposal: p2}} = Proposal.offer(birch_ctx, "arg-1", "Ship sync fix")

    # Adding comments or updated_at churn does NOT invalidate Proposal fingerprint!
    Store.put_for_test(%{path: cedar_board, domain: :work, sha: cedar_sha}, [
      %{
        "id" => "atl-1",
        "title" => "Fix upload",
        "status" => "open",
        "description" => "Desc A",
        "updated_at" => "2026-12-17T12:00:00Z",
        "comments" => [%{"body" => "New comment"}]
      }
    ])

    assert {:ok, c1} = Proposal.decide(cedar, p1, :accept)
    assert {:ok, c2} = Proposal.decide(birch, p2, :accept)
    assert c1.ticket == "atl-1"
    assert c2.ticket == "arg-1"

    # Owner Accept authorizes immediate worker start with no mandatory 15s Undo stall.
    assert is_nil(c1.dispatch_after)
    caller = %{agent_id: cedar_pm.id, session_id: cedar_sid, project: cedar}
    ticket = %{project: cedar, board: cedar_board, ref: "atl-1"}
    assert {:ok, c1_id} = Commitment.authorize(caller, ticket, "1")
    assert c1_id == c1.id

    # Dirty checkout flag does NOT stall condition/1.
    Store.put_for_test(%{path: cedar_board, domain: :work, sha: cedar_sha, dirty?: true}, [
      %{"id" => "atl-1", "title" => "Fix upload", "status" => "open"}
    ])

    assert :ready == Commitment.condition(c1)

    # hold -> accept re-scoping transition works directly.
    assert {:ok, held} =
             Commitment.command(cedar.id, cedar_pm.id, "general", "h1", "hold atl-1 1")

    assert held.instruction == "hold"

    assert {:ok, rescoped} =
             Commitment.command(
               cedar.id,
               cedar_pm.id,
               "general",
               "a2",
               "accept atl-1 2 New scope after review"
             )

    assert rescoped.instruction == "accept"
    assert rescoped.outcome == "New scope after review"
  end

  @tag spec: "ontic.workers.req.pm_handoffs"
  test "commitments.track and commitments.resolve persist scrollback-proof promises alongside ticket commitments",
       %{log: log} do
    assert Enum.any?(Ontic.Tools.Commitments.tools(), &(&1.name == "commitments.track"))
    {project, pm, board, sha} = fresh_project_with_pm!("Promise")

    Store.put_for_test(%{path: board, domain: :work, sha: sha}, [
      %{"id" => "prm-1", "title" => "Deploy patch", "status" => "open"}
    ])

    {:ok, thread} = Threads.create(project, %{title: "Release follow-up"}, by: :owner)
    sid = start!(pm, thread_id: thread.id)
    ctx = Context.for_session(Repo.get!(Session, sid))

    # Create a ticket commitment whose 15s Undo window already elapsed.
    assert {:ok, row} =
             Commitment.command(project.id, pm.id, "general", "acc-1", "accept prm-1 0 Ship fix")

    Repo.update!(
      Ecto.Changeset.change(row, dispatch_after: DateTime.add(DateTime.utc_now(), -60))
    )

    assert {:ok, tracked} =
             Tools.call(ctx, "commitments.track", %{
               "summary" => "Verify CI green after deploy",
               "next_action" => "Check GitHub Actions run and post status",
               "wake_trigger" => "pr_event",
               "due_at" => "2026-12-18T12:00:00Z"
             })

    assert %{id: promise_id, status: "open", wake_trigger: "pr_event"} = tracked

    # list_open_for_thread and list_open_for_project return BOTH the ticket commitment (past 15s!) AND the promise.
    thread_open = Commitment.list_open_for_thread(thread.id)

    assert Enum.any?(
             thread_open,
             &(&1.kind == :ticket and &1.ticket == "prm-1" and not &1.undoable?)
           )

    assert Enum.any?(thread_open, &(&1.kind == :promise and &1.id == promise_id))

    project_open = Commitment.list_open_for_project(project.id)
    assert Enum.any?(project_open, &(&1.kind == :ticket and &1.ticket == "prm-1"))
    assert Enum.any?(project_open, &(&1.kind == :promise and &1.id == promise_id))

    # Mark blocked -> retry_commitment reopens and wakes session.
    assert {:ok, %{status: "blocked"}} =
             Tools.call(ctx, "commitments.resolve", %{
               "id" => promise_id,
               "status" => "blocked",
               "resolution" => "Waiting on staging access"
             })

    assert Enum.any?(Commitment.failed_commitments(), &(&1.id == promise_id))
    assert {:ok, reopened} = Commitment.retry_commitment(promise_id)
    assert reopened.status == :open

    assert eventually(fn ->
             FakeHarness.prompts(log)
             |> Enum.any?(&((&1["text"] || "") =~ "[Ontic: commitment retry]"))
           end)

    # Resolve done -> disappears from open list.
    assert {:ok, %{status: "done"}} =
             Tools.call(ctx, "commitments.resolve", %{
               "id" => promise_id,
               "status" => "done",
               "resolution" => "CI green"
             })

    refute Enum.any?(Commitment.list_open_for_thread(thread.id), &(&1.id == promise_id))
  end
end
