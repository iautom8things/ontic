defmodule Ontic.Tools.LifecycleLockTest do
  # async: false -- migrates an isolated database for independent committing connections
  use Ontic.DataCase, async: false

  @moduletag :tools
  alias Ontic.{Agents, Helpers, Threads, Tools, ToolsHelpers}
  alias Ontic.Domains.ProfileDomain
  alias Ontic.Runtime.{Asks, Inbox}

  setup do
    database = "#{Repo.config()[:database]}_lifecycle_#{System.unique_integer([:positive])}"
    config = Keyword.merge(Repo.config(), database: database, pool: DBConnection.ConnectionPool)
    adapter = Repo.__adapter__()
    :ok = adapter.storage_up(config)
    on_exit(fn -> :ok = adapter.storage_down(config) end)
    repo = start_supervised!({Repo, Keyword.put(config, :name, nil)})
    Ecto.Migrator.run(Repo, :up, all: true, dynamic_repo: repo, log: false)
    Repo.put_dynamic_repo(repo)
    Ontic.Ontology.Seeds.run!()

    %{repo: repo}
  end

  @tag spec: "ontic.tools.watches"
  @tag spec: "ontic.runtime.session.req.watch_wake"
  @tag spec: "ontic.tools.pr"
  test "watch claim waits on session lock and timer/PR watches wait on archive before refusing",
       %{repo: repo} do
    agent = Agents.get("triage-pm")
    session = ToolsHelpers.session!(agent, harness: :codex, profile: "team")
    from = %{session_id: session.id, via: "pr.watch", watch_domain: :personal}
    {:ok, row} = Inbox.put(session.id, %{by: :peer, from: from, message_id: "watch", text: "CI"})

    {:ok, claim} =
      Repo.transaction(fn ->
        Repo.one!(
          from s in Ontic.Sessions.Session, where: s.id == ^session.id, lock: "FOR UPDATE"
        )

        claim = blocked_task(repo, fn -> Inbox.claim_watch!(session, row.id) end)

        assert Repo.one!(
                 from r in Inbox.Row, where: r.id == ^row.id, lock: "FOR UPDATE SKIP LOCKED"
               )

        Ontic.Runtime.Records.end_row!(session, :finished, DateTime.utc_now())
        claim
      end)

    assert Task.await(claim) == :already_ended
    assert is_nil(Repo.reload!(row).delivered_at)

    project = Ontic.Projects.get(agent.project_id, as: :owner)
    {:ok, _} = Ontic.Projects.update(:owner, project, %{repo_key: "northwind/archive"})
    {:ok, thread} = Threads.create(agent.project_id, %{})

    thread_session =
      ToolsHelpers.session!(agent, %{thread_id: thread.id, domain: :work, profile: "work"})

    args = %{"label" => "Deploy", "delay_seconds" => 60}

    {:ok, {timer, pr}} =
      Repo.transaction(fn ->
        Repo.update!(Ecto.Changeset.change(thread, archived_at: DateTime.utc_now()))
        timer = blocked_task(repo, fn -> Ontic.Watches.create(thread_session, args) end)
        pr = blocked_task(repo, fn -> Ontic.PrWatcher.watch(thread_session, nil, 311) end)
        {timer, pr}
      end)

    assert {:error, _} = Task.await(timer)
    assert {:error, _} = Task.await(pr)
    refute Repo.exists?(Ontic.Watches.Watch)
    refute Repo.exists?(Ontic.PrWatcher.Watch)
  end

  @tag spec: "ontic.runtime.floor.ask_settles_on_end"
  @tag spec: "ontic.runtime.floor.live_permission"
  test "live withdrawal and Run free wait for boot on the hold before touching its item", %{
    repo: repo
  } do
    session = ToolsHelpers.session!(Agents.get("triage-pm"))
    row = %{agent_id: session.agent_id, session_id: session.id, project_id: session.project_id}
    call = %{tool: "Bash", command: "pwd", input: %{}, cwd: "/", tool_use_id: "call"}
    :ok = Ontic.Runtime.Gate.Rows.open(session.id, %{mode: :gate_answered, pid: self()})
    on_exit(fn -> Ontic.Runtime.Gate.Rows.close(session.id) end)

    for {request, action} <- [
          {"turn", &Ontic.Holds.withdraw_asks/2},
          {"gate", &Asks.gate_answer/2}
        ] do
      {:ok, hold} = Ontic.Holds.open_ask(row, call, request, ["allow_once", "deny"], nil)
      item = Ontic.RuntimeCase.hold_item(hold)
      count = Repo.aggregate(Ontic.Ledger.Change, :count)

      {:ok, live} =
        Repo.transaction(fn ->
          Repo.one!(from h in Ontic.Holds.Hold, where: h.id == ^hold.id, lock: "FOR UPDATE")
          live = blocked_task(repo, fn -> action.(session.id, [request]) end)

          assert Repo.one!(
                   from i in Ontic.Pending.Item,
                     where: i.id == ^item.id,
                     lock: "FOR UPDATE SKIP LOCKED"
                 ).status == :open

          assert [withdrawn] = Asks.settle([session.id])
          assert withdrawn.id == hold.id
          live
        end)

      assert [] == Task.await(live)
      assert Repo.reload!(hold).result == Asks.receipt()
      assert Repo.reload!(item).receipt == Asks.receipt()
      assert Repo.aggregate(Ontic.Ledger.Change, :count) == count + 1
    end
  end

  @tag spec: "ontic.tools.thread_lifecycle"
  @tag spec: "ontic.helpers.settle"
  test "a lifecycle write waiting on its target already holds both profile mappings", %{
    repo: repo
  } do
    agent = Agents.get("triage-pm")

    caller =
      ToolsHelpers.session!(agent, %{harness: :claude, profile: "personal", domain: :personal})

    ctx = ToolsHelpers.ctx(caller)
    {:ok, thread} = Threads.create(agent.project_id, %{harness: :claude, profile: "work"})

    assert {:ok, %{settled: true}} =
             while_locked(repo, thread, fn ->
               Tools.call(ctx, "thread.settle", %{"thread" => thread.id})
             end)

    other = %{ctx | session: %{caller | project_id: Ecto.UUID.generate()}}

    assert {:ok, :refused} =
             Repo.transaction(fn ->
               Repo.one!(from t in Threads.Thread, where: t.id == ^thread.id, lock: "FOR UPDATE")

               task =
                 Task.async(fn ->
                   Repo.put_dynamic_repo(repo)
                   Tools.call(other, "thread.unsettle", %{"thread" => thread.id})
                 end)

               assert {:error, "No thread in your project has that id."} = Task.await(task)
               :refused
             end)

    assert {:ok, %{settled: false}} =
             while_locked(
               repo,
               thread,
               fn ->
                 Tools.call(ctx, "thread.unsettle", %{"thread" => thread.id})
               end,
               fn ->
                 Repo.update!(Ecto.Changeset.change(thread, profile: "personal"))
               end
             )

    assert %{profile: "personal", settled_at: nil} = Threads.get(thread.id)

    helper =
      ToolsHelpers.session!(Agents.get("helper"), %{
        kind: :helper,
        parent_session_id: caller.id,
        project_id: caller.project_id,
        harness: :claude,
        profile: "work",
        domain: :work
      })

    assert {:error, :busy} =
             while_locked(repo, helper, fn ->
               Helpers.commit_settlement(caller, ctx.actor, helper.id, fn _ -> :busy end)
             end)
  end

  defp while_locked(repo, row, fun, before_release \\ fn -> :ok end) do
    profiles =
      from m in ProfileDomain,
        where: m.harness == :claude and m.profile in ["personal", "work"]

    assert Repo.aggregate(profiles, :count) == 2

    {:ok, task} =
      Repo.transaction(fn ->
        Repo.one!(from r in row.__struct__, where: r.id == ^row.id, lock: "FOR UPDATE")

        task = blocked_task(repo, fun)

        assert [] = Repo.all(from m in profiles, lock: "FOR NO KEY UPDATE SKIP LOCKED")
        before_release.()
        task
      end)

    Task.await(task)
  end

  defp blocked_task(repo, fun) do
    owner = self()

    task =
      Task.async(fn ->
        Repo.put_dynamic_repo(repo)

        Repo.checkout(fn ->
          [[pid]] = Repo.query!("SELECT pg_backend_pid()").rows
          send(owner, {:backend, pid})
          fun.()
        end)
      end)

    assert_receive {:backend, pid}, 5_000

    assert Ontic.RuntimeCase.eventually(fn ->
             Repo.query!("SELECT pg_backend_pid() = ANY(pg_blocking_pids($1))", [pid]).rows ==
               [[true]]
           end)

    task
  end
end
