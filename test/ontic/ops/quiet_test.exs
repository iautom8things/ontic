Code.require_file("../backfill/backfill_helper.exs", __DIR__)
Code.require_file("../evals/evals_helper.exs", __DIR__)

defmodule Ontic.Ops.QuietTest do
  # What GET /ops/quiet reports to bin/ontic-ship
  # (ontic.deploy.req.ship_waits_for_quiet). A session counts as live while a
  # process holds its id in the runtime's registry, as a session process does.
  use OnticWeb.ConnCase, async: true

  @moduletag :ops

  import Ontic.EvalsHelper, only: [run!: 3]
  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2, clean_secrets: 1]

  alias Ontic.Agents
  alias Ontic.Ops.Quiet

  @endpoint OnticWeb.AgentEndpoint

  setup :clean_secrets

  setup do
    {:ok, s: Map.put(seed!(), :helper, Agents.get(Ontic.Helpers.template_slug()))}
  end

  # Holds the session's id in the runtime registry until the test ends, and
  # what its program runs by itself, as `since` its newest subagent started.
  defp live!(session, own_work \\ []) do
    test = self()

    start_supervised!(
      {Task,
       fn ->
         {:ok, _} = Registry.register(Ontic.Runtime.Registry, {:session, session.id}, session.id)

         for since <- own_work do
           key = Ontic.Agents.Presence.own_work_key(session.id)
           {:ok, _} = Registry.register(Ontic.Runtime.Registry, key, since)
         end

         send(test, {:live, session.id})
         receive do: (:stop -> :ok)
       end},
      id: {:live, session.id}
    )

    assert_receive {:live, _}
    session
  end

  @tag spec: "ontic.deploy.req.in_app_update"
  test "the final quiet check sees an admission that raced the drain" do
    dir = Ontic.TestTmp.dir!("drain-race")
    Ontic.TestEnv.put(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :state, dir))

    Quiet.admit(
      fn ->
        File.touch!(Quiet.drain_file())
        refute Quiet.report().quiet
      end,
      fn -> flunk("early drain") end
    )

    assert Quiet.report().quiet
  end

  @tag spec: "ontic.deploy.req.ship_waits_for_quiet"
  test "active sessions, unanswered helpers, and acceptance runs hold quiet while idle/answered/ended sessions stay quiet",
       %{s: s} do
    parent = live!(session!(s.pm, %{status: :idle}))
    live!(session!(s.chief, %{status: :waiting}))
    live!(session!(s.extractor, %{kind: :extractor, status: :running}))
    session!(s.pm, %{status: :running})
    session!(s.helper, %{kind: :helper, status: :ended, end_reason: :finished})

    answered_helper =
      live!(session!(s.helper, %{kind: :helper, status: :idle, parent_session_id: parent.id}))

    {:ok, answer} =
      Ontic.Runtime.Inbox.put(parent.id, %{
        message_id: Ontic.Helpers.answer_id(answered_helper.id),
        by: :peer,
        from: %{session_id: answered_helper.id, via: "helpers.answer"},
        text: "Answered."
      })

    :ok = Ontic.Runtime.Inbox.delivered!(answer.id)
    assert Quiet.report() == %{quiet: true, waiting_on: [], agents: 0, acceptance_running: false}

    Ontic.Repo.update!(Ecto.Changeset.change(answered_helper, status: :running))
    assert %{quiet: false, waiting_on: ["1 helper running"]} = Quiet.report()

    live!(session!(s.helper, %{kind: :helper, status: :idle}))
    assert %{quiet: false, waiting_on: ["2 helpers running"]} = Quiet.report()

    live!(session!(s.pm, %{status: :running}))
    live!(session!(s.worker, %{kind: :worker, ticket_ref: "app-q02.815", status: :starting}))
    Ontic.BackfillHelper.questions!(s.triage, 10)
    eval = live!(session!(s.pm, %{kind: :eval, status: :running}))
    run!(s.triage, :claude, %{status: :running, session_id: eval.id})

    assert Quiet.report() == %{
             quiet: false,
             waiting_on: ["2 sessions still busy", "2 helpers running"],
             agents: 4,
             acceptance_running: true
           }
  end

  @tag spec: "ontic.deploy.req.ship_waits_for_quiet"
  test "a subagent holds quiet for half an hour, and only while its session is idle", %{s: s} do
    ago = &DateTime.add(DateTime.utc_now(), -&1, :minute)

    # One that never reported its end, one whose session waits on the owner, and a command.
    live!(session!(s.pm, %{status: :idle}), [ago.(31)])
    live!(session!(s.chief, %{status: :waiting}), [ago.(1)])
    live!(session!(s.pm, %{status: :idle}), [nil])
    assert Quiet.report().quiet

    chat = live!(session!(s.pm, %{status: :idle}), [ago.(28)])
    # The updaters stop waiting for exactly these words after a while.
    assert %{waiting_on: ["1 session still busy"], agents: 1} = Quiet.report()
    assert Quiet.report(except: chat.id).quiet
  end

  @tag spec: "ontic.deploy.req.ship_waits_for_quiet"
  test "GET /ops/quiet answers the report behind the ops bearer and excludes the caller session",
       %{s: s} do
    Ontic.TestTmp.own_root!(:config)
    File.write!(Ontic.Ops.Key.path(), "ops-key-for-tests")
    worker = live!(session!(s.worker, %{kind: :worker, ticket_ref: "app-q02.815"}))

    assert %{quiet: false} = Quiet.report()
    assert %{quiet: true, waiting_on: []} = Quiet.report(except: worker.id)

    live!(session!(s.helper, %{kind: :helper}))

    quiet = fn path, bearer ->
      build_conn() |> put_req_header("authorization", "Bearer " <> bearer) |> get(path)
    end

    assert quiet.("/ops/quiet", "wrong") |> json_response(401)
    dir = Ontic.TestTmp.dir!("drain-ops")
    Ontic.TestEnv.put(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :state, dir))
    File.touch!(Quiet.drain_file())

    assert %{"draining" => true, "quiet" => false} =
             quiet.("/ops/quiet?drain=1", "ops-key-for-tests") |> json_response(200)

    assert quiet.("/ops/quiet?except=#{worker.id}&drain=1", "ops-key-for-tests")
           |> json_response(200) ==
             %{
               "draining" => true,
               "quiet" => false,
               "waiting_on" => ["1 helper running"],
               "agents" => 1,
               "acceptance_running" => false
             }

    assert quiet.("/ops/quiet?except=#{worker.id}", "ops-key-for-tests") |> json_response(200) ==
             %{
               "quiet" => false,
               "waiting_on" => ["1 helper running"],
               "agents" => 1,
               "acceptance_running" => false
             }
  end

  @tag spec: "ontic.deploy.req.ship_waits_for_quiet"
  test "starting workers, starting chats, undelivered inbox rows, worker tasks, and executing critical Oban jobs hold quiet",
       %{s: s} do
    # 1. Worker row in status: :starting (e.g., running worktree setup before session spawn)
    {:ok, {_change, starting_worker}} =
      Ontic.Ledger.transact(
        {:system, :workers},
        "Test starting worker",
        fn _ ->
          Ontic.Repo.insert(%Ontic.Workers.Worker{
            ticket_ref: "app-start-#{System.unique_integer([:positive])}",
            title: "Provisioning worktree",
            repo: "ontic",
            status: :starting,
            mode: :prompt,
            domain: :work
          })
        end
      )

    assert %{quiet: false, waiting_on: ["1 worker starting"]} = Quiet.report()

    {:ok, _} =
      Ontic.Ledger.transact(
        {:system, :workers},
        "Test started worker",
        fn _ ->
          Ontic.Repo.update(Ecto.Changeset.change(starting_worker, status: :started))
        end
      )

    assert Quiet.report().quiet

    # 2. Live chat session in status: :starting holds quiet when not draining
    starting_chat = live!(session!(s.pm, %{status: :starting}))
    assert %{quiet: false, waiting_on: ["1 session still busy"]} = Quiet.report()
    Ontic.Repo.update!(Ecto.Changeset.change(starting_chat, status: :idle))
    assert Quiet.report().quiet

    # 3. Live logical session with undelivered waiting session_inbox row holds quiet when not draining,
    #    and does not deadlock once drain is active (drain defers inbox dispatch until after restart)
    {:ok, thread} = Ontic.Threads.create(s.triage, %{title: "Quiet inbox test"})
    chat = session!(s.pm, %{status: :idle, thread_id: thread.id})
    test_pid = self()

    start_supervised!(
      {Task,
       fn ->
         reg_key = Ontic.Runtime.registry_key({:thread, thread.id})
         {:ok, _} = Registry.register(Ontic.Runtime.Registry, reg_key, {chat.id, "jti-1"})
         send(test_pid, {:logical_live, chat.id})
         receive do: (:stop -> :ok)
       end},
      id: {:logical_live, chat.id}
    )

    assert_receive {:logical_live, _}

    {:ok, inbox_row} =
      Ontic.Runtime.Inbox.put(chat.id, %{
        message_id: "quiet-msg-1",
        by: :system,
        from: %{via: "test"},
        text: "Queued prompt"
      })

    assert %{quiet: false, waiting_on: ["1 session still busy"]} = Quiet.report()
    assert Quiet.report(except: chat.id).quiet

    dir = Ontic.TestTmp.dir!("deploy-drain")
    Ontic.TestEnv.put(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :state, dir))
    deploy_drain = Quiet.deploy_drain_file(Ecto.UUID.generate())
    File.touch!(deploy_drain)
    assert Quiet.draining?()
    assert Quiet.report().quiet
    File.rm!(deploy_drain)
    refute Quiet.draining?()

    :ok = Ontic.Runtime.Inbox.delivered!(inbox_row.id)
    assert Quiet.report().quiet

    # 4. In-flight worker task holds quiet
    sup = start_supervised!(Task.Supervisor)

    {:ok, task_pid} =
      Task.Supervisor.start_child(sup, fn ->
        send(test_pid, {:task_started, self()})
        receive do: (:release -> :ok)
      end)

    assert_receive {:task_started, ^task_pid}

    assert %{quiet: false, waiting_on: ["1 background task running"]} =
             Quiet.report(worker_tasks: sup)

    ref = Process.monitor(task_pid)
    send(task_pid, :release)
    assert_receive {:DOWN, ^ref, :process, ^task_pid, :normal}
    assert Quiet.report(worker_tasks: sup).quiet

    # A reply that is still read for what it leaves to the owner counts as such a task.
    {:ok, reading} = Task.Supervisor.start_child(sup, fn -> receive(do: (:release -> :ok)) end)
    Ontic.TestEnv.put(:reply_tasks, sup)
    assert %{waiting_on: ["1 background task running"]} = Quiet.report()
    ref = Process.monitor(reading)
    send(reading, :release)
    assert_receive {:DOWN, ^ref, :process, ^reading, :normal}
    assert Quiet.report().quiet

    # 5. Executing critical Oban jobs hold quiet; non-executing and non-critical jobs do not
    for worker_name <- [
          "Ontic.Jobs.WatchTick",
          "Ontic.Jobs.WorktreeCreate",
          "Ontic.Jobs.ScheduleTick",
          "Ontic.Jobs.PrWatchPoll",
          "Ontic.Jobs.WorkerNotify",
          "Ontic.Jobs.CommandTick",
          "Ontic.Jobs.CommandTell"
        ] do
      job =
        Ontic.Repo.insert!(%Oban.Job{
          worker: worker_name,
          queue: "default",
          state: "executing",
          args: %{}
        })

      assert %{quiet: false, waiting_on: ["1 background job running"]} = Quiet.report()
      Ontic.Repo.delete!(job)
    end

    # Non-critical executing job or scheduled critical job does not block quiet
    Ontic.Repo.insert!(%Oban.Job{
      worker: "Ontic.Jobs.SourceRefresh",
      queue: "sources_refresh",
      state: "executing",
      args: %{}
    })

    Ontic.Repo.insert!(%Oban.Job{
      worker: "Ontic.Jobs.WatchTick",
      queue: "watches",
      state: "scheduled",
      args: %{}
    })

    assert Quiet.report().quiet
  end
end
