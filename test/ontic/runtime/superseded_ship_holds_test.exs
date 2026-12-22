defmodule Ontic.Runtime.SupersededShipHoldsTest do
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  alias Ontic.{Holds, Ledger, Pending, Projects, Repo, TestTmp, ToolsHelpers}
  alias Ontic.Agents.Presence
  alias Ontic.Runtime.Asks
  alias Ontic.Runtime.Gate.Call
  alias Ontic.Workers.Worker

  defp fresh_project!(domain) do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{
        name: "Ontic Test #{u}",
        slug: "ontic-test-#{u}",
        domain: domain
      })

    {:ok, pm} = Ontic.Projects.Lead.ensure(:owner, project)
    {project, pm}
  end

  defp ship_worker!(worker_agent, attrs) do
    ref = Map.fetch!(attrs, :ticket_ref)
    repo_dir = Map.get(attrs, :repo, "/tmp/ontic")
    worktree = Map.get(attrs, :worktree, Path.join([repo_dir, ".worktrees", ref]))
    title = Map.get(attrs, :title, "Ship #{ref}")
    session_status = Map.get(attrs, :session_status, :ended)

    session =
      ToolsHelpers.session!(worker_agent, %{
        kind: :worker,
        ticket_ref: ref,
        worktree: worktree,
        status: session_status,
        end_reason: if(session_status == :ended, do: :finished, else: nil)
      })

    {:ok, {_change, worker}} =
      Ledger.transact({:system, :test}, "Ship worker for test", fn _change ->
        {:ok,
         Repo.insert!(%Worker{
           ticket_ref: ref,
           title: title,
           repo: repo_dir,
           worktree: worktree,
           mode: :prompt,
           status: :started,
           session_id: session.id,
           session_ids: [session.id],
           domain: :personal
         })}
      end)

    {worker, session}
  end

  defp open_decision!(session, attrs \\ %{}) do
    {:ok, hold} =
      Holds.open_decision_ask(
        %{agent_id: session.agent_id, session_id: session.id, project_id: session.project_id},
        Map.merge(
          %{
            topic: "Ship f01a7c8a0 (PR 435)",
            question: "Should I proceed with shipping f01a7c8a0?",
            options: [%{"label" => "Ship now"}, %{"label" => "Hold"}]
          },
          attrs
        )
      )

    hold
  end

  defp init_git_repo!(label) do
    dir = TestTmp.physical_dir!(label)
    git!(dir, ["init", "--quiet", "--initial-branch=main"])
    File.write!(Path.join(dir, "README.md"), "first\n")
    git!(dir, ["add", "README.md"])
    git!(dir, ["commit", "--quiet", "-m", "parent commit"])
    parent_sha = git_output!(dir, ["rev-parse", "HEAD"])

    File.write!(Path.join(dir, "README.md"), "second\n")
    git!(dir, ["add", "README.md"])
    git!(dir, ["commit", "--quiet", "-m", "child commit"])
    child_sha = git_output!(dir, ["rev-parse", "HEAD"])

    {dir, parent_sha, child_sha}
  end

  defp git!(dir, args) do
    {_out, 0} = System.cmd("git", ["-C", dir | args], env: git_env(), stderr_to_stdout: true)
    :ok
  end

  defp git_output!(dir, args) do
    {out, 0} = System.cmd("git", ["-C", dir | args], env: git_env(), stderr_to_stdout: true)
    String.trim(out)
  end

  defp git_env do
    [
      {"GIT_AUTHOR_NAME", "Ontic test"},
      {"GIT_AUTHOR_EMAIL", "test@ontic.invalid"},
      {"GIT_COMMITTER_NAME", "Ontic test"},
      {"GIT_COMMITTER_EMAIL", "test@ontic.invalid"},
      {"GIT_DIR", nil},
      {"GIT_WORK_TREE", nil},
      {"GIT_INDEX_FILE", nil}
    ]
  end

  test "withdraws ship worker decision_ask hold and settles pending_item on direct serving_sha match",
       %{seeded: s} do
    ref = "adhoc-ship-f01a7c8a0-pr-0f88"

    {_worker, session} =
      ship_worker!(s.worker, %{ticket_ref: ref, title: "Ship f01a7c8a0 (PR 435)"})

    hold = open_decision!(session)
    [item] = Pending.open_for(:hold, "hold_id", hold.id)

    assert Presence.waiting({:worker, ref}) == 1
    Phoenix.PubSub.subscribe(Ontic.PubSub, Presence.topic())

    withdrawn =
      Asks.withdraw_superseded_ship_holds(
        serving_sha: "f01a7c8a01234567890abcdef1234567890abcde",
        repo_dir: "/tmp/ontic",
        ancestor_fn: fn _, _, _ -> flunk("direct prefix match should not invoke ancestor_fn") end
      )

    assert [updated] = withdrawn
    assert updated.id == hold.id
    assert updated.status == :withdrawn
    assert updated.result == "Superseded: f01a7c8a0 is already live in f01a7c8a0."

    assert Pending.open_for(:hold, "hold_id", hold.id) == []
    settled_item = Pending.get(item.id)
    assert settled_item.status == :settled
    assert settled_item.offers == []
    assert settled_item.receipt == updated.result
    assert Presence.waiting({:worker, ref}) == 0
    assert_received {:thread_changed, {:worker, ^ref}}
  end

  test "never touches non-ship decision_ask holds even when text mentions the serving SHA",
       %{seeded: s} do
    {_project, pm} = fresh_project!(:work)
    pm_session = ToolsHelpers.session!(pm)

    pm_hold =
      open_decision!(pm_session, %{
        topic: "Cache eviction policy",
        question: "After commit f01a7c8a0, should Cedar use LRU or TTL?"
      })

    {_regular_worker, worker_session} =
      ship_worker!(s.worker, %{
        ticket_ref: "bw-4201",
        title: "Refactor cache eviction"
      })

    worker_hold =
      open_decision!(worker_session, %{
        topic: "API pagination",
        question: "Commit f01a7c8a0 changed cursor encoding. Keep opaque cursors?"
      })

    assert [] ==
             Asks.withdraw_superseded_ship_holds(
               serving_sha: "f01a7c8a0",
               repo_dir: "/tmp/ontic",
               ancestor_fn: fn _, _, _ -> true end
             )

    assert Holds.get(pm_hold.id).status == :pending
    assert Holds.get(worker_hold.id).status == :pending
  end

  @tag spec: "ontic.runtime.floor.hold_lifecycle"
  test "never touches tool holds on a ship worker", %{seeded: s} do
    ref = "adhoc-ship-f01a7c8a0-pr-0f88"

    {_worker, session} =
      ship_worker!(s.worker, %{ticket_ref: ref, title: "Ship f01a7c8a0 (PR 435)"})

    {:ok, tool_hold} =
      Holds.open_tool(
        %{agent_id: session.agent_id, session_id: session.id, project_id: session.project_id},
        %Call{
          tool: "Bash",
          command: "rm -rf /outside/path",
          cwd: "/tmp/ontic",
          paths: ["/outside/path"],
          tool_use_id: "tu-ship-1"
        },
        :delete,
        "digest-ship-tool-1"
      )

    [tool_item] = Pending.open_for(:hold, "hold_id", tool_hold.id)

    assert [] ==
             Asks.withdraw_superseded_ship_holds(
               serving_sha: "f01a7c8a0",
               repo_dir: "/tmp/ontic",
               ancestor_fn: fn _, _, _ -> true end
             )

    assert Holds.get(tool_hold.id).status == :pending
    assert Pending.get(tool_item.id).status == :open
  end

  test "real git merge-base --is-ancestor confirms parent to child and rejects child to parent or bogus SHA",
       %{seeded: s} do
    {repo_dir, parent_sha, child_sha} = init_git_repo!("ship-holds-git")
    parent_short = String.slice(parent_sha, 0, 9)
    child_short = String.slice(child_sha, 0, 9)

    {_parent_worker, parent_session} =
      ship_worker!(s.worker, %{
        ticket_ref: "adhoc-ship-#{parent_short}-pr-a1b2",
        title: "Ship #{parent_short}",
        repo: repo_dir
      })

    parent_hold =
      open_decision!(parent_session, %{
        topic: "Ship #{parent_short}",
        question: "Proceed with shipping #{parent_short}?"
      })

    {_child_worker, child_session} =
      ship_worker!(s.worker, %{
        ticket_ref: "adhoc-ship-#{child_short}-pr-c3d4",
        title: "Ship #{child_short}",
        repo: repo_dir
      })

    child_hold =
      open_decision!(child_session, %{
        topic: "Ship #{child_short}",
        question: "Proceed with shipping #{child_short}?"
      })

    {_bogus_worker, bogus_session} =
      ship_worker!(s.worker, %{
        ticket_ref: "adhoc-ship-deadbeef9-pr-e5f6",
        title: "Ship deadbeef9",
        repo: repo_dir
      })

    bogus_hold =
      open_decision!(bogus_session, %{
        topic: "Ship deadbeef9",
        question: "Proceed with shipping deadbeef9?"
      })

    # When serving parent_sha: parent_hold matches directly, child_hold is NOT an ancestor, bogus_hold is NOT an ancestor.
    assert [%{id: parent_id}] =
             Asks.withdraw_superseded_ship_holds(
               serving_sha: parent_sha,
               repo_dir: repo_dir
             )

    assert parent_id == parent_hold.id
    assert Holds.get(child_hold.id).status == :pending
    assert Holds.get(bogus_hold.id).status == :pending

    # Re-open a second parent ship hold and verify serving child_sha withdraws it via real git ancestry.
    parent_hold_2 =
      open_decision!(parent_session, %{
        topic: "Confirm ship #{parent_short}",
        question: "Retry shipping #{parent_short}?"
      })

    withdrawn =
      Asks.withdraw_superseded_ship_holds(
        serving_sha: child_sha,
        repo_dir: repo_dir
      )

    withdrawn_ids = MapSet.new(withdrawn, & &1.id)
    assert MapSet.member?(withdrawn_ids, parent_hold_2.id)
    assert MapSet.member?(withdrawn_ids, child_hold.id)
    refute MapSet.member?(withdrawn_ids, bogus_hold.id)

    assert Holds.get(parent_hold_2.id).result ==
             "Superseded: #{parent_short} is already live in #{child_short}."

    assert Holds.get(bogus_hold.id).status == :pending
  end
end
