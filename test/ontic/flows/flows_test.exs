defmodule Ontic.Flows.FlowsTest do
  use Ontic.RuntimeCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :workers

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, FakeHarness, Flows, Paths, Repo, Threads, Tools, ToolsHelpers}
  alias Ontic.Flows.{Reducer, Run, Step}
  alias Ontic.Jobs.{FlowAdvance, ReliabilitySweep}
  alias Ontic.Runtime.{Inbox, Records}
  alias Ontic.Sessions.Session

  defmodule SecretRedactor do
    @behaviour Ontic.Secrets

    @impl Ontic.Secrets
    def screen(text, _opts) do
      case :binary.match(text, "sk-flow-secret") do
        {start, length} -> {:found, [%{kind: "token", start: start, length: length}]}
        :nomatch -> :clean
      end
    end
  end

  setup do
    put_env(Ontic.Watches, ready: true)
    :ok
  end

  describe "pure Reducer" do
    @tag spec: "ontic.workers.req.oban_flows"
    test "sequential mode advances one step at a time and carries prior outputs into later prompts" do
      run = %Run{id: "run-seq", title: "Seq", mode: :sequential, status: :queued, context: %{}}

      s0 = %Step{
        id: "s0",
        stage_index: 0,
        name: "gather",
        prompt: "Gather data",
        status: :pending,
        attempt: 0,
        max_attempts: 2
      }

      s1 = %Step{
        id: "s1",
        stage_index: 1,
        name: "draft",
        role: "writer",
        prompt: "Draft from {{steps.gather.output}}",
        status: :pending,
        attempt: 0,
        max_attempts: 2
      }

      assert :fan_out_join in Run.modes()
      assert :queued in Run.statuses()
      assert :pending in Step.statuses()
      refute Run.terminal?(run)
      refute Step.terminal?(s0)

      # Initial plan dispatches only step 0.
      plan1 = Reducer.plan(run, [s0, s1])
      assert plan1.run_status == :running
      assert plan1.current_stage == 0

      assert [%{step: %{id: "s0"}, attempt: 1, retry?: false, prompt: "Gather data" <> _}] =
               plan1.dispatch

      refute plan1.notify_parent

      # While step 0 is running, reducer waits (fixed point).
      s0_running = %{s0 | status: :running, attempt: 1}
      plan_wait = Reducer.plan(%{run | status: :running}, [s0_running, s1])
      assert plan_wait.dispatch == []
      assert plan_wait.run_status == :running
      refute plan_wait.notify_parent

      # Once step 0 completes, reducer dispatches step 1 with step 0 output in context and prompt.
      s0_done = %{s0_running | status: :completed, output: "Metric=42"}
      plan2 = Reducer.plan(%{run | status: :running}, [s0_done, s1])
      assert plan2.current_stage == 1
      assert plan2.context["stages"]["0"]["gather"] == "Metric=42"
      assert [%{step: %{id: "s1"}, attempt: 1, prompt: prompt1}] = plan2.dispatch
      assert prompt1 =~ "Role: writer"
      assert prompt1 =~ "Draft from Metric=42"
      assert prompt1 =~ "Prior stage results:"
      assert prompt1 =~ "Metric=42"

      # Once step 1 completes, run completes and wakes parent.
      s1_done = %{s1 | status: :completed, attempt: 1, output: "Report ready"}
      plan3 = Reducer.plan(%{run | status: :running, context: plan2.context}, [s0_done, s1_done])
      assert plan3.run_status == :completed
      assert plan3.terminal?
      assert plan3.notify_parent
      assert plan3.context["stages"]["1"]["draft"] == "Report ready"

      # Terminal runs are idempotent no-ops.
      plan4 =
        Reducer.plan(%{run | status: :completed, context: plan3.context}, [s0_done, s1_done])

      assert plan4.changed? == false
      assert plan4.notify_parent == false
      assert plan4.dispatch == []
    end

    @tag spec: "ontic.workers.req.oban_flows"
    test "parallel mode dispatches all pending steps immediately and completes when all finish" do
      run = %Run{id: "run-par", title: "Par", mode: :parallel, status: :queued, context: %{}}

      s0 = %Step{
        id: "p0",
        stage_index: 0,
        name: "a",
        prompt: "Check A",
        status: :pending,
        attempt: 0,
        max_attempts: 2
      }

      s1 = %Step{
        id: "p1",
        stage_index: 1,
        name: "b",
        prompt: "Check B",
        status: :pending,
        attempt: 0,
        max_attempts: 2
      }

      plan = Reducer.plan(run, [s0, s1])
      assert plan.run_status == :running
      assert Enum.map(plan.dispatch, & &1.step.id) == ["p0", "p1"]

      # Waiting while one finishes and one still runs.
      plan_half =
        Reducer.plan(%{run | status: :running}, [
          %{s0 | status: :completed, attempt: 1, output: "A ok"},
          %{s1 | status: :running, attempt: 1}
        ])

      assert plan_half.dispatch == []
      assert plan_half.run_status == :running
      refute plan_half.terminal?

      # Both finished -> completed.
      plan_done =
        Reducer.plan(%{run | status: :running}, [
          %{s0 | status: :completed, attempt: 1, output: "A ok"},
          %{s1 | status: :completed, attempt: 1, output: "B ok"}
        ])

      assert plan_done.run_status == :completed
      assert plan_done.notify_parent
      assert plan_done.context["steps"]["a"]["output"] == "A ok"
      assert plan_done.context["steps"]["b"]["output"] == "B ok"
    end

    @tag spec: "ontic.workers.req.oban_flows"
    test "fan_out_join enforces stage barriers, retries failed steps, fails on exhausted retries, and cancels cleanly" do
      run = %Run{id: "run-foj", title: "FOJ", mode: :fan_out_join, status: :queued, context: %{}}

      a = %Step{
        id: "a",
        stage_index: 0,
        name: "critic",
        role: "skeptic",
        prompt: "Critique",
        status: :pending,
        attempt: 0,
        max_attempts: 2
      }

      b = %Step{
        id: "b",
        stage_index: 0,
        name: "builder",
        role: "architect",
        prompt: "Build",
        status: :pending,
        attempt: 0,
        max_attempts: 2
      }

      j = %Step{
        id: "j",
        stage_index: 1,
        name: "join",
        prompt: "Synthesize both",
        status: :pending,
        attempt: 0,
        max_attempts: 2
      }

      # Stage 0 fans out in parallel; stage 1 stays untouched.
      p0 = Reducer.plan(run, [a, b, j])
      assert p0.current_stage == 0
      assert Enum.map(p0.dispatch, & &1.step.id) == ["a", "b"]

      # Barrier holds when A finishes while B is still running.
      a_done = %{a | status: :completed, attempt: 1, output: "Risks found"}
      b_run = %{b | status: :running, attempt: 1}
      p_barrier = Reducer.plan(%{run | status: :running}, [a_done, b_run, j])
      assert p_barrier.dispatch == []
      assert p_barrier.current_stage == 0

      # Retryable failure on B (attempt 1 < max_attempts 2) dispatches retry attempt 2.
      b_fail_1 = %{b_run | status: :failed, error: "transient timeout"}
      p_retry = Reducer.plan(%{run | status: :running}, [a_done, b_fail_1, j])
      assert [%{step: %{id: "b"}, attempt: 2, retry?: true}] = p_retry.dispatch
      assert p_retry.run_status == :running

      # Exhausted failure on B (attempt 2 >= max_attempts 2) fails run and cancels pending stage 1.
      b_fail_2 = %{b | status: :failed, attempt: 2, error: "permanent failure"}
      p_fail = Reducer.plan(%{run | status: :running}, [a_done, b_fail_2, j])
      assert p_fail.run_status == :failed
      assert p_fail.terminal?
      assert p_fail.notify_parent
      assert p_fail.cancel_step_ids == ["j"]
      assert p_fail.error =~ "Step builder failed after 2 attempt(s): permanent failure"

      # Once both stage-0 steps succeed, stage-1 join receives combined stage-0 outputs.
      b_done = %{b | status: :completed, attempt: 2, output: "Clean design"}
      p_join = Reducer.plan(%{run | status: :running}, [a_done, b_done, j])
      assert p_join.current_stage == 1
      assert [%{step: %{id: "j"}, attempt: 1, prompt: join_prompt}] = p_join.dispatch
      assert join_prompt =~ "Risks found"
      assert join_prompt =~ "Clean design"

      # Explicit cancel marks pending and running steps cancelled and collects live sessions.
      cancel_plan =
        Reducer.cancel(
          %{run | status: :running},
          [a_done, %{b | status: :running, attempt: 1, session_id: "sess-live-b"}, j],
          "No longer needed"
        )

      assert cancel_plan.run_status == :cancelled
      assert cancel_plan.cancel_step_ids == ["b", "j"]
      assert cancel_plan.stop_session_ids == ["sess-live-b"]
      assert cancel_plan.error == "No longer needed"
    end
  end

  describe "transactional engine, FlowAdvance, secret screening, and parent wake" do
    @tag spec: "ontic.workers.req.oban_flows"
    test "executes a 2-stage fan_out_join flow end-to-end, screens secrets, and wakes parent thread once",
         %{seeded: s, log: log} do
      put_env(Ontic.Secrets, impl: SecretRedactor)

      test_pid = self()

      put_env(Ontic.Flows,
        dispatcher: fn _run, step, prompt ->
          send(test_pid, {:dispatched, step.name, step.stage_index, step.attempt, prompt})
          {:ok, %{session_id: Ecto.UUID.generate(version: 7)}}
        end
      )

      {:ok, thread} = Threads.create(s.triage, %{title: "Flows E2E thread"}, by: :owner)
      parent_sid = start!(s.pm, thread_id: thread.id)
      await_event(parent_sid, {:session_started, _})

      assert FlowAdvance.__opts__()[:queue] == :orchestration
      assert FlowAdvance.__opts__()[:max_attempts] == 10

      {:ok, run} =
        Flows.start_run(%{
          title: "Architecture review",
          mode: :fan_out_join,
          project_id: s.triage.id,
          parent_thread_id: thread.id,
          parent_session_id: parent_sid,
          domain: :work,
          steps: [
            %{name: "security", stage: 0, role: "security reviewer", prompt: "Audit auth"},
            %{name: "perf", stage: 0, role: "perf engineer", prompt: "Check latency"},
            %{name: "synth", stage: 1, role: "lead architect", prompt: "Combine findings"}
          ]
        })

      assert run.status == :queued
      assert length(run.steps) == 3

      assert_enqueued(
        worker: FlowAdvance,
        queue: :orchestration,
        args: %{"flow_run_id" => run.id}
      )

      # Advance 1: dispatches both stage-0 steps in parallel; stage-1 stays pending.
      assert :ok = FlowAdvance.perform(%Oban.Job{args: %{"flow_run_id" => run.id}})
      assert_received {:dispatched, "security", 0, 1, sec_prompt}
      assert sec_prompt =~ "Audit auth"
      assert_received {:dispatched, "perf", 0, 1, perf_prompt}
      assert perf_prompt =~ "Check latency"
      refute_received {:dispatched, "synth", _, _, _}

      run = Flows.get_run(run.id)
      assert run.status == :running
      assert run.current_stage == 0
      [sec_step, perf_step, synth_step] = run.steps
      assert sec_step.status == :running
      assert perf_step.status == :running
      assert synth_step.status == :pending

      # Complete security step with a secret in its output -> secret is redacted!
      {:ok, sec_done} =
        Flows.record_step_result(sec_step.id, {:ok, "Leaked key sk-flow-secret in auth.ex"})

      assert sec_done.status == :completed
      assert sec_done.output == "Leaked key [redacted] in auth.ex"
      refute sec_done.output =~ "sk-flow-secret"

      # Barrier check: advancing while perf is still running must NOT dispatch stage 1.
      assert :ok = perform_job(FlowAdvance, %{"flow_run_id" => run.id})
      refute_received {:dispatched, "synth", _, _, _}

      assert Flows.get_run(run.id).steps |> Enum.find(&(&1.name == "synth")) |> Map.get(:status) ==
               :pending

      # Complete perf step -> stage 1 dispatches with both stage-0 screened outputs.
      {:ok, _perf_done} = Flows.record_step_result(perf_step.id, {:ok, "P99 latency is 12ms"})
      assert :ok = perform_job(FlowAdvance, %{"flow_run_id" => run.id})

      assert_received {:dispatched, "synth", 1, 1, synth_prompt}
      assert synth_prompt =~ "Combine findings"
      assert synth_prompt =~ "Leaked key [redacted] in auth.ex"
      assert synth_prompt =~ "P99 latency is 12ms"
      refute synth_prompt =~ "sk-flow-secret"

      mid_run = Flows.get_run(run.id)
      assert mid_run.current_stage == 1
      assert mid_run.context["stages"]["0"]["security"] == "Leaked key [redacted] in auth.ex"
      assert mid_run.context["stages"]["0"]["perf"] == "P99 latency is 12ms"

      # Complete stage 1 -> run completes and wakes parent thread with full screened summary.
      {:ok, _synth_done} =
        Flows.record_step_result(synth_step.id, {:ok, "Rotate token and ship. Latency is fine."})

      assert :ok = perform_job(FlowAdvance, %{"flow_run_id" => run.id})

      finished = Flows.get_run(run.id)
      assert finished.status == :completed
      assert finished.finished_at != nil
      assert finished.context["stages"]["1"]["synth"] == "Rotate token and ship. Latency is fine."

      assert eventually(fn ->
               Enum.any?(
                 FakeHarness.prompts(log),
                 &(&1["session"] == parent_sid and
                     &1["text"] =~ "Flow completed: Architecture review")
               )
             end)

      wake_text =
        Enum.find_value(FakeHarness.prompts(log), fn p ->
          if p["session"] == parent_sid and p["text"] =~ "Flow completed: Architecture review",
            do: p["text"]
        end)

      assert wake_text =~ "Leaked key [redacted] in auth.ex"
      assert wake_text =~ "P99 latency is 12ms"
      assert wake_text =~ "Rotate token and ship. Latency is fine."
      refute wake_text =~ "sk-flow-secret"

      # Re-running FlowAdvance is strictly idempotent (never double-wakes).
      assert :ok = perform_job(FlowAdvance, %{"flow_run_id" => run.id})

      assert Repo.aggregate(
               from(r in Inbox.Row,
                 where: r.message_id == ^Flows.completion_message_id(run.id)
               ),
               :count
             ) == 1
    end

    @tag spec: "ontic.workers.req.oban_flows"
    test "retries transient failures and fails run cancelling pending stages when retries exhaust",
         %{seeded: s, log: log} do
      {:ok, thread} = Threads.create(s.triage, %{title: "Flow failure thread"}, by: :owner)
      parent_sid = start!(s.pm, thread_id: thread.id)
      await_event(parent_sid, {:session_started, _})

      put_env(Ontic.Flows,
        dispatcher: fn _run, _step, _prompt ->
          {:error, "harness unavailable"}
        end
      )

      {:ok, run} =
        Flows.start_run(%{
          title: "Failing pipeline",
          mode: :sequential,
          project_id: s.triage.id,
          parent_thread_id: thread.id,
          parent_session_id: parent_sid,
          steps: [
            %{name: "step_one", prompt: "Do 1", max_attempts: 2},
            %{name: "step_two", prompt: "Do 2", max_attempts: 2}
          ]
        })

      # Attempt 1 fails -> step fails with attempt 1, run stays running for retry.
      assert :ok = perform_job(FlowAdvance, %{"flow_run_id" => run.id})
      after_1 = Flows.get_run(run.id)
      assert after_1.status == :running

      assert [
               %{name: "step_one", status: :failed, attempt: 1},
               %{name: "step_two", status: :pending}
             ] = after_1.steps

      # Attempt 2 fails -> retries exhausted; next advance marks run :failed and cancels step_two.
      assert :ok = perform_job(FlowAdvance, %{"flow_run_id" => run.id})
      assert :ok = perform_job(FlowAdvance, %{"flow_run_id" => run.id})

      failed = Flows.get_run(run.id)
      assert failed.status == :failed
      assert failed.error =~ "Step step_one failed after 2 attempt(s): harness unavailable"

      assert [
               %{name: "step_one", status: :failed, attempt: 2},
               %{name: "step_two", status: :cancelled}
             ] = failed.steps

      assert eventually(fn ->
               Enum.any?(
                 FakeHarness.prompts(log),
                 &(&1["session"] == parent_sid and &1["text"] =~ "Flow failed: Failing pipeline")
               )
             end)
    end

    @tag spec: "ontic.workers.req.oban_flows"
    test "default helper dispatcher launches a real helper session, captures its reply via StepWatcher, and advances the flow",
         %{seeded: s} do
      parent_sid = start!(s.pm)
      await_event(parent_sid, {:session_started, _})

      {:ok, run} =
        Flows.start_run(%{
          title: "Live helper flow",
          mode: :sequential,
          project_id: s.triage.id,
          parent_session_id: parent_sid,
          domain: :work,
          steps: [
            %{name: "check", prompt: "Verify live helper dispatch", harness: "claude"}
          ]
        })

      assert :ok = FlowAdvance.perform(%Oban.Job{args: %{"flow_run_id" => run.id}})

      assert eventually(fn ->
               case Flows.get_run(run.id) do
                 %Run{steps: [%Step{status: :completed, session_id: sid, output: out}]}
                 when is_binary(sid) and is_binary(out) ->
                   true

                 _ ->
                   false
               end
             end)

      assert :ok = FlowAdvance.perform(%Oban.Job{args: %{"flow_run_id" => run.id}})
      finished = Flows.get_run(run.id)
      assert finished.status == :completed
      assert [%Step{status: :completed, session_id: helper_sid, output: output}] = finished.steps
      assert String.trim(output) != ""
      assert is_binary(Repo.get!(Session, helper_sid).council_answer_text)
    end
  end

  describe "crash and restart survival" do
    @tag spec: "ontic.workers.req.oban_flows"
    test "reconcile_stuck and ReliabilitySweep harvest persisted council_answer_text, advance stage 1, and finish the run",
         %{seeded: s} do
      template = Agents.get("helper")
      parent = ToolsHelpers.session!(s.pm)

      helper_session =
        Records.create!(%{
          agent_id: template.id,
          agent_version_id: Agents.current_version(template).id,
          kind: :helper,
          harness: :claude,
          model: "opus",
          profile: "work",
          domain: :work,
          project_id: s.triage.id,
          cwd: Paths.workdir("triage"),
          parent_session_id: parent.id,
          status: :running,
          started_at: DateTime.utc_now()
        })

      test_pid = self()

      put_env(Ontic.Flows,
        dispatcher: fn _run, step, prompt ->
          send(test_pid, {:crash_test_dispatch, step.name, prompt})

          if step.stage_index == 0 do
            {:ok, %{session_id: helper_session.id}}
          else
            {:ok, %{output: "Final synthesis from: #{prompt}"}}
          end
        end
      )

      {:ok, run} =
        Flows.start_run(%{
          title: "Crash-proof pipeline",
          mode: :fan_out_join,
          project_id: s.triage.id,
          domain: :work,
          steps: [
            %{name: "research", stage: 0, prompt: "Inspect cluster"},
            %{name: "decide", stage: 1, prompt: "Make decision"}
          ]
        })

      # Dispatch stage 0 -> attaches helper_session.id and marks research :running.
      assert :ok = perform_job(FlowAdvance, %{"flow_run_id" => run.id})
      assert_received {:crash_test_dispatch, "research", _}

      [stage0, _stage1] = Flows.get_run(run.id).steps
      assert stage0.status == :running
      assert stage0.session_id == helper_session.id

      # Simulate crash/restart: no Oban jobs exist, live watcher is gone, and the
      # helper session finished with its screened answer persisted in Postgres.
      Repo.delete_all(Oban.Job)

      Repo.update_all(
        from(sess in Session, where: sess.id == ^helper_session.id),
        set: [
          status: :ended,
          end_reason: :finished,
          ended_at: DateTime.utc_now(),
          council_outcome: :answered,
          council_answer_text: "Cluster healthy; zero stalled queues."
        ]
      )

      # ReliabilitySweep invokes Flows.reconcile_stuck/1 -> harvests output & enqueues FlowAdvance!
      report = ReliabilitySweep.run(DateTime.utc_now())
      assert stage0.id in report.flows.harvested
      assert run.id in report.flows.enqueued

      assert_enqueued(
        worker: FlowAdvance,
        queue: :orchestration,
        args: %{"flow_run_id" => run.id}
      )

      # Running the reconciled FlowAdvance dispatches stage 1 with stage 0's harvested answer and finishes!
      assert :ok = perform_job(FlowAdvance, %{"flow_run_id" => run.id})
      assert_received {:crash_test_dispatch, "decide", decide_prompt}
      assert decide_prompt =~ "Cluster healthy; zero stalled queues."

      assert :ok = perform_job(FlowAdvance, %{"flow_run_id" => run.id})

      completed = Flows.get_run(run.id)
      assert completed.status == :completed

      assert completed.context["stages"]["0"]["research"] ==
               "Cluster healthy; zero stalled queues."

      assert completed.context["stages"]["1"]["decide"] =~ "Cluster healthy; zero stalled queues."
    end

    @tag spec: "ontic.workers.req.oban_flows"
    # A finished step's session as a stop of Ontic leaves it: idle, with no process.
    defp step_row!(s, parent, attrs) do
      template = Agents.get("helper")

      Records.create!(
        Map.merge(
          %{
            agent_id: template.id,
            agent_version_id: Agents.current_version(template).id,
            kind: :helper,
            harness: :claude,
            model: "opus",
            profile: "work",
            domain: :work,
            project_id: s.triage.id,
            cwd: Paths.workdir("triage"),
            parent_session_id: parent.id,
            harness_session_id: "h-step",
            pointer: %{"id" => "h-step"},
            status: :idle,
            started_at: DateTime.utc_now()
          },
          attrs
        )
      )
    end

    defp one_step!(s, parent, session_id) do
      put_env(Ontic.Flows, dispatcher: fn _, _, _ -> {:ok, %{session_id: session_id}} end)

      {:ok, run} =
        Flows.start_run(%{
          title: "One step",
          mode: :sequential,
          project_id: s.triage.id,
          parent_session_id: parent.id,
          domain: :work,
          steps: [%{name: "look", prompt: "Look"}]
        })

      assert :ok = perform_job(FlowAdvance, %{"flow_run_id" => run.id})
      run
    end

    @tag spec: "ontic.workers.req.oban_flows"
    test "a stop between the end of a flow and its notice does not lose the notice", %{seeded: s} do
      parent = ToolsHelpers.session!(s.pm)

      put_env(Ontic.Flows,
        dispatcher: fn _, _, _ -> {:ok, %{output: "Done."}} end,
        notifier: fn _, _, _ -> raise "Ontic stops here" end
      )

      {:ok, run} =
        Flows.start_run(%{
          title: "Cut at the end",
          mode: :sequential,
          project_id: s.triage.id,
          parent_session_id: parent.id,
          domain: :work,
          steps: [%{name: "look", prompt: "Look"}]
        })

      Oban.drain_queue(queue: :orchestration, with_recursion: true)
      assert Flows.get_run(run.id).status == :completed
      assert Inbox.waiting(parent.id) == []

      put_env(Ontic.Flows, dispatcher: fn _, _, _ -> flunk("nothing left to do") end)

      for _ <- 1..3,
          do: Oban.drain_queue(queue: :orchestration, with_scheduled: true)

      assert [%{text: text}] = Inbox.waiting(parent.id)
      assert text =~ "Flow completed: Cut at the end"
    end

    @tag spec: "ontic.workers.req.oban_flows"
    test "a flow's notice that its parent cannot take now is kept for later", %{seeded: s} do
      parent = ToolsHelpers.session!(s.pm, %{status: :ended, end_reason: :idle})
      launch = Ontic.Env.get(Ontic.Runtime.Launch, [])
      broken = Keyword.put(launch, :shim_dir, Ontic.TestTmp.dir!("flow-no-harness"))
      put_env(Ontic.Runtime.Launch, broken)
      put_env(Ontic.Flows, dispatcher: fn _, _, _ -> {:ok, %{output: "Done."}} end)

      {:ok, run} =
        Flows.start_run(%{
          title: "Kept",
          mode: :sequential,
          project_id: s.triage.id,
          parent_session_id: parent.id,
          domain: :work,
          steps: [%{name: "look", prompt: "Look"}]
        })

      Oban.drain_queue(queue: :orchestration, with_recursion: true)
      message_id = Flows.completion_message_id(run.id)
      assert [job] = all_enqueued(worker: Ontic.Jobs.HelperDeliver)
      assert job.args["message_id"] == message_id
    end

    @tag spec: "ontic.workers.req.oban_flows"
    test "after a restart the parent of a flow hears the flow, never a single step", %{seeded: s} do
      parent = ToolsHelpers.session!(s.pm)
      now = DateTime.utc_now()

      # One step answered before the stop, and one was cut in its turn.
      answered = step_row!(s, parent, %{council_answer_text: "All good."})
      cut = step_row!(s, parent, %{status: :running, harness_session_id: "h-cut"})
      turn = %Ontic.Sessions.Turn{seq: 1, by: :system, started_at: now}
      Repo.insert!(%{turn | session_id: answered.id, ended_at: now, stop_reason: "end_turn"})
      Repo.insert!(%{turn | session_id: cut.id})
      run = one_step!(s, parent, answered.id)
      cut_run = one_step!(s, parent, cut.id)

      Ontic.Runtime.Recovery.run([Repo.reload!(answered), Repo.reload!(cut)], &{:ok, &1.id})
      refute Ontic.Helpers.answering?(cut.id)
      assert [%{status: :running}] = Flows.get_run(cut_run.id).steps

      Flows.reconcile_stuck()
      Oban.drain_queue(queue: :orchestration, with_recursion: true)
      assert Flows.get_run(run.id).status == :completed

      assert [%{text: text}] = Inbox.waiting(parent.id)
      assert text =~ "Flow completed: One step"
      assert text =~ "All good."
    end

    @tag spec: "ontic.workers.req.oban_flows"
    test "a flow job and an answer that a stop cut run again at boot", %{seeded: s} do
      parent = ToolsHelpers.session!(s.pm)

      {:ok, flow} = FlowAdvance.enqueue(Ecto.UUID.generate())
      from = %{message_id: "helper-cut", via: "helpers.answer"}
      {:ok, answer} = Ontic.Jobs.HelperDeliver.enqueue(parent.id, "Cut.", from)
      before = DateTime.utc_now()

      for job <- [flow, answer] do
        job
        |> Ecto.Changeset.change(state: "executing", attempt: 1)
        |> Ecto.Changeset.change(attempted_at: DateTime.add(before, -60))
        |> Repo.update!()
      end

      Ontic.Watches.Reconcile.requeue(before)
      assert %{state: "available", attempt: 0} = Repo.reload!(flow)
      assert %{state: "available", attempt: 0} = Repo.reload!(answer)
    end

    test "reconcile_stuck harvests crashed sessions without answer text and recovers jobless queued runs",
         %{seeded: s} do
      template = Agents.get("helper")
      parent = ToolsHelpers.session!(s.pm)

      crashed_session =
        Records.create!(%{
          agent_id: template.id,
          agent_version_id: Agents.current_version(template).id,
          kind: :helper,
          harness: :claude,
          model: "opus",
          profile: "work",
          domain: :work,
          project_id: s.triage.id,
          cwd: Paths.workdir("triage"),
          parent_session_id: parent.id,
          status: :ended,
          end_reason: :crashed,
          started_at: DateTime.utc_now(),
          ended_at: DateTime.utc_now()
        })

      put_env(Ontic.Flows,
        dispatcher: fn _run, _step, _prompt -> {:ok, %{session_id: crashed_session.id}} end
      )

      {:ok, run} =
        Flows.start_run(%{
          title: "Crashed step recovery",
          mode: :sequential,
          steps: [%{name: "probe", prompt: "Probe host", max_attempts: 2}]
        })

      assert :ok = perform_job(FlowAdvance, %{"flow_run_id" => run.id})
      [step] = Flows.get_run(run.id).steps
      assert step.status == :running

      Repo.delete_all(Oban.Job)

      reconciled = Flows.reconcile_stuck()
      assert step.id in reconciled.harvested
      assert run.id in reconciled.enqueued

      [reloaded_step] = Flows.get_run(run.id).steps
      assert reloaded_step.status == :failed
      assert reloaded_step.error =~ "crashed"
      assert_enqueued(worker: FlowAdvance, args: %{"flow_run_id" => run.id})
    end
  end

  describe "what a card says" do
    @tag spec: "ontic.workers.req.flow_lines"
    test "a flow and its steps keep a screened goal, which is optional and at most 140 characters",
         %{seeded: s} do
      put_env(Ontic.Secrets, impl: SecretRedactor)
      ctx = s.pm |> ToolsHelpers.session!() |> ToolsHelpers.ctx()
      step = %{"name" => "Audit login tests", "prompt" => "Audit them"}

      start = fn goal, step ->
        Tools.call(ctx, "flows.start", %{
          "title" => "Login release",
          "goal" => goal,
          "mode" => "sequential",
          "steps" => [step]
        })
      end

      goal = "Say if the login release is safe, key sk-flow-secret."
      assert {:ok, started} = start.(goal, Map.put(step, "goal", "Find tests that never run."))
      assert started.goal == "Say if the login release is safe, key [redacted]."
      assert [%{goal: "Find tests that never run."}] = started.steps

      # It stands in the flow's own definition, and the status reads it from there.
      run = Flows.get_run(started.run_id)
      assert run.definition["goal"] == started.goal
      assert Run.step_goals(run) == %{"Audit login tests" => "Find tests that never run."}
      assert {:ok, status} = Tools.call(ctx, "flows.status", %{"run_id" => run.id})
      assert status.goal == started.goal

      # A step's name shows on the card and stands in for a flow's goal, so it is screened too.
      assert {:ok, named} = start.(nil, %{step | "name" => "Try sk-flow-secret"})
      assert [%{name: "Try [redacted]"}] = named.steps
      named = Flows.get_run(named.run_id)
      refute inspect(named, limit: :infinity) =~ "sk-flow-secret"

      assert {:error, "Duplicate step name Try [redacted]."} =
               Tools.call(ctx, "flows.start", %{
                 "title" => "Twice",
                 "mode" => "parallel",
                 "steps" => [
                   %{step | "name" => "Try sk-flow-secret"},
                   %{step | "name" => "Try [redacted]"}
                 ]
               })

      long = String.duplicate("a", 141)
      assert {:error, "goal must be at most 140 characters."} = start.(long, step)

      assert {:error, "Step Audit login tests goal must be at most 140 characters."} =
               start.(nil, Map.put(step, "goal", long))

      assert {:ok, %{goal: nil, steps: [%{goal: nil}]}} = start.(nil, step)

      # The tool asks for them and refuses no caller that leaves them out.
      tool = Enum.find(Ontic.Tools.Flows.tools(), &(&1.name == "flows.start"))
      assert tool.input_schema["required"] == ["title", "mode", "steps"]
      assert tool.description =~ "Good:" and tool.description =~ "Bad:"
    end

    @tag spec: "ontic.workers.req.flow_lines"
    test "every step is asked to open its answer with a sentence that stands alone" do
      step = %Step{name: "join", prompt: "Combine", stage_index: 1}
      prior = %Step{name: "audit", output: "All good.", stage_index: 0}

      assert Reducer.render_prompt(step, [], %{}) =~
               ~r/\ACombine\n\n---\nHow to answer: open with one/

      assert Reducer.render_prompt(step, [prior], %{}) =~ ~r/All good\.\n\n---\nHow to answer/
    end

    @tag spec: "ontic.workers.req.flow_lines"
    test "a running step says its latest tool and how many it used, never the input, once a second",
         %{seeded: s} do
      parent = ToolsHelpers.session!(s.pm)
      session = step_row!(s, parent, %{status: :running})
      run = one_step!(s, parent, session.id)
      run_id = run.id
      :ok = Phoenix.PubSub.subscribe(Ontic.PubSub, Flows.live_topic())
      :ok = Flows.watch_step(session.id)

      use_tool = fn call, name ->
        tool = %{call_id: call, name: name, kind: :other, summary: "cat private.txt"}
        event = {:event, %{event: {:tool_started, tool}}}

        Phoenix.PubSub.broadcast(
          Ontic.PubSub,
          Ontic.Runtime.topic(session.id),
          {:session, session.id, event}
        )
      end

      doing = fn -> Flows.activity([Flows.get_run(run_id)])[session.id] end
      assert eventually(fn -> doing.() == %{tool: nil, tools: 0} end)

      use_tool.("c1", "Bash")
      assert_receive {:flow_activity, ^run_id}
      assert doing.() == %{tool: "Bash", tools: 1}

      # The same call again is no new tool, and the next words wait for the second.
      use_tool.("c1", "Bash")
      use_tool.("c2", "Read")
      refute_receive {:flow_activity, ^run_id}, 300
      assert doing.() == %{tool: "Read", tools: 2}
      assert_receive {:flow_activity, ^run_id}, 2_000

      # The entry goes with the step.
      {:ok, _} = Flows.cancel_run(run_id)
      assert Flows.activity([Flows.get_run(run_id)]) == %{}
    end
  end

  describe "MCP tools (flows.start, flows.status, flows.cancel)" do
    @tag spec: "ontic.tools.flows"
    test "every agent receives flows.*, a helper too, and full tool lifecycle obeys domain scoping",
         %{seeded: s} do
      assert Enum.map(Ontic.Tools.Flows.tools(), & &1.name) == [
               "flows.start",
               "flows.status",
               "flows.cancel"
             ]

      for agent <- [s.pm, s.chief, Agents.get("helper")] do
        granted = agent |> Agents.current_version() |> Tools.list() |> Enum.map(& &1["name"])
        assert "flows_start" in granted
        assert "flows_status" in granted
        assert "flows_cancel" in granted
      end

      {:ok, thread} = Threads.create(s.triage, %{title: "Flow tool thread"}, by: :owner)
      pm_session = ToolsHelpers.session!(s.pm, %{thread_id: thread.id})
      pm_ctx = ToolsHelpers.ctx(pm_session)

      # 1. flows.start binds caller's thread, session, project, and domain.
      assert {:ok, started} =
               Tools.call(pm_ctx, "flows.start", %{
                 "title" => "Release checklist",
                 "mode" => "fan_out_join",
                 "steps" => [
                   %{
                     "name" => "lint",
                     "stage" => 0,
                     "prompt" => "Check formatting",
                     "harness" => "claude"
                   },
                   %{"name" => "tests", "stage" => 0, "prompt" => "Check tests", "role" => "qa"},
                   %{"name" => "summary", "stage" => 1, "prompt" => "Summarize results"}
                 ]
               })

      assert is_binary(started.run_id)
      assert started.mode == "fan_out_join"
      assert started.status == "queued"
      assert length(started.steps) == 3

      db_run = Flows.get_run(started.run_id)
      assert db_run.parent_thread_id == thread.id
      assert db_run.parent_session_id == pm_session.id
      assert db_run.project_id == s.triage.id
      assert db_run.domain == :work

      # 2. flows.status by run_id returns live progress and step details.
      assert {:ok, status} = Tools.call(pm_ctx, "flows.status", %{"run_id" => started.run_id})
      assert status.run_id == started.run_id
      assert status.progress == %{total: 3, completed: 0, running: 0, failed: 0}

      # 3. flows.status without run_id lists active runs for the caller's thread.
      assert {:ok, %{runs: listed, total: total}} = Tools.call(pm_ctx, "flows.status", %{})
      assert total >= 1
      assert Enum.any?(listed, &(&1.run_id == started.run_id))

      # 4. Domain isolation: a personal flow from Chief of Staff is hidden from a work PM.
      chief_session = ToolsHelpers.session!(s.chief)
      chief_ctx = ToolsHelpers.ctx(chief_session)

      assert {:ok, personal_flow} =
               Tools.call(chief_ctx, "flows.start", %{
                 "title" => "Personal trip plan",
                 "mode" => "sequential",
                 "steps" => [%{"name" => "flights", "prompt" => "Find flights"}]
               })

      assert Flows.get_run(personal_flow.run_id).domain == :personal

      assert {:error, msg} =
               Tools.call(pm_ctx, "flows.status", %{"run_id" => personal_flow.run_id})

      assert msg =~ "Unknown flow run"

      assert {:error, cancel_err} =
               Tools.call(pm_ctx, "flows.cancel", %{"run_id" => personal_flow.run_id})

      assert cancel_err =~ "Unknown flow run"

      # 5. flows.cancel cancels the work flow cleanly, and late step completions do not overwrite it.
      assert {:ok, cancelled} =
               Tools.call(pm_ctx, "flows.cancel", %{
                 "run_id" => started.run_id,
                 "reason" => "Superseded by hotfix"
               })

      assert cancelled.status == "cancelled"
      assert cancelled.error == "Superseded by hotfix"
      assert Enum.all?(cancelled.steps, &(&1.status == "cancelled"))

      [first_step | _] = db_run.steps
      assert {:ok, ignored} = Flows.record_step_result(first_step.id, {:ok, "Late answer"})
      assert ignored.status == :cancelled

      # 6. A helper starts one too.
      helper_session =
        ToolsHelpers.session!(Agents.get("helper"), %{
          kind: :helper,
          parent_session_id: pm_session.id,
          project_id: s.triage.id
        })

      assert {:ok, nested} =
               Tools.call(ToolsHelpers.ctx(helper_session), "flows.start", %{
                 "title" => "Nested",
                 "mode" => "sequential",
                 "steps" => [%{"name" => "x", "prompt" => "No"}]
               })

      assert Flows.get_run(nested.run_id).parent_session_id == helper_session.id
    end
  end
end
