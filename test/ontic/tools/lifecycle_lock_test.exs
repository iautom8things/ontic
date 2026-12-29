defmodule Ontic.Tools.LifecycleLockTest do
  # async: false -- migrates an isolated database for independent committing connections
  use Ontic.DataCase, async: false

  @moduletag :tools
  alias Ontic.{Agents, Helpers, LockWait, Threads, Tools, ToolsHelpers}
  alias Ontic.Runtime.{Asks, Inbox}

  setup do: %{repo: LockWait.start!()}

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
  test "a lifecycle write waits for its target", %{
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

  @tag spec: "ontic.tools.thread_tidy"
  test "a settle asks for the pin and the domain again once it has the row", %{repo: repo} do
    {:ok, own} = Threads.create_standalone(%{profile: "work"})
    at = %{thread_id: own.id, harness: own.harness, profile: "work", domain: :work}
    ctx = ToolsHelpers.ctx(ToolsHelpers.session!(Agents.get("plain"), at))
    missing = "No thread in your project has that id."

    call = fn name, key -> fn -> Tools.call(ctx, name, %{"threads" => [key]}) end end

    left = fn {:ok, %{left_alone: [%{why: why}]} = answer} ->
      {why, Map.delete(answer, :left_alone)}
    end

    # Pinned while the settle waits.
    chat = chat!("pin")
    {:ok, thread} = Threads.create_standalone(%{title: "Loose", profile: "work"})

    pin_thread = fn ->
      Repo.update!(Ecto.Changeset.change(thread, pinned_at: DateTime.utc_now()))
    end

    for {row, key, pin} <- [
          {chat, chat.slug, fn -> {:ok, _} = Agents.pin(chat) end},
          {thread, thread.id, pin_thread}
        ] do
      answer = while_locked(repo, row, call.("thread.settle", key), pin)
      assert left.(answer) == {"Left alone. It is pinned.", %{settled: []}}
      refute Repo.reload!(row).settled_at
    end

    # Moved to a personal login and renamed while the call waits: nothing changes, and the
    # answer holds neither the new name nor a reason.
    for {name, done_as} <- [{"thread.settle", :settled}, {"thread.unsettle", :unsettled}] do
      chat = chat!("move")
      {:ok, thread} = Threads.create_standalone(%{title: "Loose", profile: "work"})

      move_chat = fn ->
        {:ok, _} =
          Agents.update(:owner, chat, %{name: "Private", profile: "personal"}, chat.version)
      end

      move_thread = fn ->
        Repo.update!(Ecto.Changeset.change(thread, title: "Private", profile: "personal"))
      end

      for {row, key, move} <- [{chat, chat.slug, move_chat}, {thread, thread.id, move_thread}] do
        settled_at = if name == "thread.unsettle", do: settled!(row)
        answer = while_locked(repo, row, call.(name, key), move)
        assert left.(answer) == {missing, %{done_as => []}}
        refute inspect(answer) =~ "Private"
        assert Repo.reload!(row).settled_at == settled_at
      end
    end
  end

  defp settled!(%Agents.Agent{} = chat), do: elem(Agents.settle(chat), 1).settled_at
  defp settled!(thread), do: elem(Threads.settle(thread), 1).settled_at

  defp chat!(slug) do
    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "#{slug}-#{System.unique_integer([:positive])}",
        name: "Garden",
        kind: :chat,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask,
        tools: ["thread.*"]
      })

    agent
  end

  defp while_locked(repo, row, fun, before_release \\ fn -> :ok end) do
    {:ok, task} =
      Repo.transaction(fn ->
        Repo.one!(from r in row.__struct__, where: r.id == ^row.id, lock: "FOR UPDATE")

        task = blocked_task(repo, fun)
        before_release.()
        task
      end)

    Task.await(task)
  end

  defp blocked_task(repo, fun) do
    {task, _backend} = LockWait.waiting(repo, LockWait.backend(), fun)
    task
  end
end
