defmodule Ontic.FlowsPubSubTest do
  use Ontic.RuntimeCase, async: true

  @moduletag :workers

  alias Ontic.{Agents, Flows, Projects, Threads}

  setup do
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    :ok = Phoenix.PubSub.subscribe(Ontic.PubSub, Flows.topic())
    :ok
  end

  defp fresh_project_and_thread! do
    u = System.unique_integer([:positive])
    pm = Agents.current_version(Agents.get("triage-pm"))

    {:ok, project} =
      Projects.create(:owner, %{name: "FlowPub #{u}", slug: "flowpub-#{u}", domain: :work})

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "flowpub-#{u}",
        name: "FlowPub #{u} PM",
        kind: :chat,
        project_id: project.id,
        harness: pm.harness,
        model: pm.model,
        profile: pm.profile,
        permission: pm.permission,
        tools: pm.tools
      })

    {:ok, project} = Projects.update(:owner, project, %{lead_agent_id: agent.id})
    {:ok, thread} = Threads.create(project, %{title: "Flow thread #{u}"}, by: :owner)
    {project, agent, thread}
  end

  @tag spec: "ontic.workers.req.flows_pubsub_and_ui"
  test "topic/0 is test-isolated and start_run, advance, record_step_result, and cancel_run broadcast after commit" do
    assert is_binary(Flows.topic())
    assert Flows.topic() =~ "flows"

    {project, _agent, thread} = fresh_project_and_thread!()

    {:ok, run} =
      Flows.start_run(%{
        title: "Broadcast lifecycle test",
        mode: :fan_out_join,
        domain: :work,
        project_id: project.id,
        parent_thread_id: thread.id,
        steps: [
          %{name: "critic", role: "reviewer", stage_index: 0, prompt: "Critique code"},
          %{name: "builder", role: "engineer", stage_index: 0, prompt: "Check build"},
          %{name: "join", role: "lead", stage_index: 1, prompt: "Combine"}
        ]
      })

    run_id = run.id
    assert_receive {:flow_changed, ^run_id}
    # Committed row is immediately visible after the broadcast arrives.
    assert %Ontic.Flows.Run{id: ^run_id, status: :queued} = Flows.get_run(run_id)

    # advance dispatches Stage 0 steps and broadcasts after commit.
    dispatcher = fn _run, step, _prompt ->
      {:ok, %{session_id: Ecto.UUID.generate(), thread_id: thread.id, step: step.name}}
    end

    {:ok, running} = Flows.advance(run_id, dispatcher: dispatcher)
    assert running.status == :running
    assert_receive {:flow_changed, ^run_id}

    step_a = Enum.find(running.steps, &(&1.name == "critic"))
    {:ok, updated_step} = Flows.record_step_result(step_a.id, {:ok, "All good"}, enqueue: false)
    assert updated_step.status == :completed
    assert_receive {:flow_changed, ^run_id}

    # Terminal step re-record is a no-op and does not broadcast spuriously.
    {:ok, ^updated_step} = Flows.record_step_result(step_a.id, {:ok, "Duplicate"}, enqueue: false)
    refute_receive {:flow_changed, ^run_id}, 50

    # cancel_run broadcasts once on transition, not on idempotent re-cancel.
    {:ok, cancelled} = Flows.cancel_run(run_id, "Owner cancelled")
    assert cancelled.status == :cancelled
    assert_receive {:flow_changed, ^run_id}

    {:ok, ^cancelled} = Flows.cancel_run(run_id, "Again")
    refute_receive {:flow_changed, ^run_id}, 50
  end

  @tag spec: "ontic.workers.req.flows_pubsub_and_ui"
  test "for_thread/2 orders active runs before recent terminal runs with ordered steps preloaded" do
    {project, agent, thread} = fresh_project_and_thread!()
    session = Ontic.ToolsHelpers.session!(agent, project_id: project.id, domain: :work)

    {:ok, run_done} =
      Flows.start_run(%{
        title: "Older completed flow",
        mode: :sequential,
        domain: :work,
        project_id: project.id,
        parent_thread_id: thread.id,
        steps: [
          %{name: "step-b", stage_index: 1, prompt: "Second"},
          %{name: "step-a", stage_index: 0, prompt: "First"}
        ]
      })

    {:ok, _} = Flows.cancel_run(run_done.id, "Stopped")

    {:ok, run_active} =
      Flows.start_run(%{
        title: "Active fan-out flow",
        mode: :fan_out_join,
        domain: :work,
        project_id: project.id,
        parent_thread_id: thread.id,
        steps: [
          %{name: "alpha", stage_index: 0, prompt: "A"},
          %{name: "beta", stage_index: 0, prompt: "B"},
          %{name: "merge", stage_index: 1, prompt: "M"}
        ]
      })

    {:ok, session_run} =
      Flows.start_run(%{
        title: "Canonical PM flow",
        mode: :parallel,
        domain: :work,
        project_id: project.id,
        parent_session_id: session.id,
        steps: [%{name: "scan", stage_index: 0, prompt: "Scan"}]
      })

    runs = Flows.for_thread(thread.id)
    assert Enum.map(runs, & &1.id) == [run_active.id, run_done.id]
    assert Enum.map(hd(runs).steps, & &1.stage_index) == [0, 0, 1]
    assert Enum.map(List.last(runs).steps, & &1.name) == ["step-a", "step-b"]

    active_only = Flows.for_thread(thread.id, status: :active)
    assert Enum.map(active_only, & &1.id) == [run_active.id]

    canonical_runs = Flows.for_thread(nil, session_ids: [session.id], project_id: project.id)
    assert Enum.map(canonical_runs, & &1.id) == [session_run.id]

    assert Flows.for_thread(nil) == []
    assert Flows.for_thread("not-a-uuid") == []
  end

  @tag spec: "ontic.workers.req.flows_pubsub_and_ui"
  test "active_counts/1 counts queued and running flows by project, thread, and domain" do
    {project, _agent, thread} = fresh_project_and_thread!()

    {:ok, r1} =
      Flows.start_run(%{
        title: "Queued work flow",
        mode: :sequential,
        domain: :work,
        project_id: project.id,
        parent_thread_id: thread.id,
        steps: [%{name: "one", stage_index: 0, prompt: "Run 1"}]
      })

    {:ok, r2} =
      Flows.start_run(%{
        title: "Running work flow",
        mode: :sequential,
        domain: :work,
        project_id: project.id,
        parent_thread_id: thread.id,
        steps: [%{name: "one", stage_index: 0, prompt: "Run 2"}]
      })

    {:ok, _} = Flows.advance(r2.id, dispatcher: fn _, _, _ -> {:ok, Ecto.UUID.generate()} end)

    {:ok, r3} =
      Flows.start_run(%{
        title: "Cancelled flow excluded",
        mode: :sequential,
        domain: :work,
        project_id: project.id,
        parent_thread_id: thread.id,
        steps: [%{name: "one", stage_index: 0, prompt: "Run 3"}]
      })

    {:ok, _} = Flows.cancel_run(r3.id)

    counts = Flows.active_counts(project_id: project.id, domain: :work)
    assert counts.total == 2
    assert counts.queued == 1
    assert counts.running == 1
    assert counts.by_project[project.id] == 2
    assert counts.by_thread[thread.id] == 2

    personal = Flows.active_counts(project_id: project.id, domain: :personal)
    assert personal.total == 0
    _ = r1
  end
end
