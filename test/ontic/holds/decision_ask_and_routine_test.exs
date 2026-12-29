defmodule Ontic.Holds.DecisionAskAndRoutineTest do
  use Ontic.RuntimeCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :holds

  alias Ontic.{Agents, Attention, FakeHarness, Holds, Pending, Projects, Repo, Schedules, Tools}
  alias Ontic.Agents.Presence
  alias Ontic.Ontology.{Fact, Node}
  alias Ontic.Sessions.Session
  alias Ontic.Tools.Context

  defp fresh_pm!(domain) do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{
        name: "Project #{u}",
        slug: "proj-#{u}",
        domain: domain
      })

    {:ok, pm} = Ontic.Projects.Lead.ensure(:owner, project)
    {project, pm}
  end

  defp ctx_for(session), do: Context.for_session(Repo.get!(Session, session))

  # The answer, its six seconds and the job that tells the agent.
  defp decide!(hold, choice, note \\ nil) do
    {:ok, %{id: id}} = Holds.answer_decision(hold, choice, note)
    sent = Holds.send_answer(id, DateTime.add(DateTime.utc_now(), 7))
    message = "decision-answer:" <> id

    [args] =
      for %{args: %{"message_id" => ^message} = args} <- all_enqueued(worker: Holds.Notify),
          do: args

    :ok = perform_job(Holds.Notify, args)
    sent
  end

  test "decisions.ask opens a hold, answers into a confirmed agreement, supersedes cleanly, and supports dismissal",
       %{log: log} do
    {project, pm} = fresh_pm!(:work)
    sid = start!(pm)
    ctx = ctx_for(sid)

    assert {:ok, result} =
             Tools.call(ctx, "decisions.ask", %{
               "topic" => "Cache eviction policy",
               "question" => "Should Cedar use LRU or TTL-based eviction for session tokens?",
               "options" => [
                 %{"label" => "TTL 15m", "summary" => "Predictable memory ceiling"},
                 %{"label" => "LRU 10k", "summary" => "Hot sessions stay warm"}
               ],
               "recommendation" => "TTL 15m — simpler invalidation during deploys",
               "impact" => "Affects atl-42 worker and Redis memory budget"
             })

    assert %{hold_id: hold_id, hold: "h-" <> _, status: "pending", topic: "Cache eviction policy"} =
             result

    hold = Holds.get(hold_id)
    assert hold.kind == :decision_ask
    assert hold.status == :pending
    assert hold.project_id == project.id
    assert Presence.waiting({:chat, pm.id}) >= 1

    state = Attention.state(cards: [], agents: false, fleet: false)
    assert Enum.any?(state.decision_asks, &(&1.data.hold.id == hold.id))
    assert Enum.any?(state.rows, &(&1.kind == :decision_ask and &1.data.hold.id == hold.id))

    assert {:error, :not_offered} = Holds.approve(:owner, hold.id)

    assert {:ok, %{hold: decided, fact: %Fact{} = fact, node: %Node{} = node}} =
             decide!(hold.id, "TTL 15m", "Keep deploys stateless")

    assert decided.status == :approved
    assert decided.result =~ "TTL 15m"
    assert decided.result =~ "[[#{fact.ref}]]"
    assert node.kind_key == "decision"
    assert node.project_id == project.id
    assert fact.predicate == "agreement"
    assert fact.review == :confirmed
    # The answer says nothing without its question.
    assert fact.value =~ ~r/^Should Cedar use .*\? TTL 15m\. Keep deploys stateless$/
    assert Pending.open_for(:hold, "hold_id", hold.id) == []
    assert {:error, :decided} = Holds.answer_decision(hold.id, "LRU 10k")

    assert eventually(fn ->
             FakeHarness.prompts(log)
             |> Enum.any?(fn prompt ->
               text = prompt["text"] || ""

               text =~ "[Ontic: decision answered]" and text =~ "[[#{fact.ref}]]" and
                 text =~ "TTL 15m"
             end)
           end)

    assert {:ok, %{hold_id: second_id}} =
             Tools.call(ctx, "decisions.ask", %{
               "topic" => "Cache eviction policy",
               "question" => "Switch to LRU after memory upgrade?",
               "options" => ["LRU 10k", "Keep TTL 15m"]
             })

    assert {:ok, %{fact: second_fact}} = decide!(second_id, "LRU 10k")
    assert Repo.reload!(fact).status == :replaced
    assert Repo.reload!(fact).replaced_by_id == second_fact.id

    assert {:ok, %{hold_id: dismiss_id}} =
             Tools.call(ctx, "decisions.ask", %{
               "topic" => "Retry backoff",
               "question" => "Use jitter?",
               "options" => ["Yes", "No"]
             })

    assert {:ok, denied} = Holds.deny(:owner, dismiss_id, "Decide this yourself")
    assert denied.status == :denied

    assert eventually(fn ->
             FakeHarness.prompts(log)
             |> Enum.any?(fn prompt ->
               text = prompt["text"] || ""
               text =~ "[Ontic: decision dismissed]" and text =~ "Decide this yourself"
             end)
           end)
  end

  @tag spec: "ontic.runtime.floor.withdraw_decision"
  test "decisions.withdraw takes back a question of its own thread, open ones only" do
    {project, _pm} = fresh_pm!(:work)
    project = Projects.get_by_slug(project.slug, as: :owner)

    [ctx, other] =
      for title <- ["Import", "Export"] do
        {:ok, thread} = Ontic.Threads.create(project, %{title: title})

        {:ok, sid} =
          Ontic.Runtime.start_session(Agents.get(thread.agent_id), thread_id: thread.id)

        ctx_for(sid)
      end

    assert ctx.agent.id == other.agent.id

    ask = fn ->
      {:ok, %{hold: ref}} =
        Tools.call(ctx, "decisions.ask", %{
          "topic" => "Retry backoff",
          "question" => "Use jitter?",
          "options" => ["Yes", "No"]
        })

      ref
    end

    waiting? = fn ref ->
      state = Attention.state(cards: [], agents: false, fleet: false)
      Enum.any?(state.rows, &(&1.kind == :decision_ask and &1.data.hold.ref == ref))
    end

    ref = ask.()
    assert waiting?.(ref)
    assert {:error, _not_yours} = Tools.call(other, "decisions.withdraw", %{"hold" => ref})
    assert waiting?.(ref)

    assert {:ok, %{hold: ^ref}} = Tools.call(ctx, "decisions.withdraw", %{"hold" => ref})
    refute waiting?.(ref)
    hold = Holds.get(ref)
    assert hold.status == :withdrawn
    assert Pending.open_for(:hold, "hold_id", hold.id) == []
    assert {:error, :decided} = Holds.answer_decision(ref, "Yes")

    decided = ask.()
    {:ok, _} = decide!(decided, "Yes")

    assert {:ok, %{status: :approved, answer: answer}} =
             Tools.call(ctx, "decisions.withdraw", %{"hold" => decided})

    assert answer =~ "Decided: Yes"
    assert Holds.get(decided).status == :approved
  end

  test "routines.propose blocks cross-domain targets and one-tap approve creates the Schedule and wakes the PM",
       %{log: log} do
    {_project, pm} = fresh_pm!(:work)
    sid = start!(pm)
    ctx = ctx_for(sid)

    chief = Agents.get("chief-of-staff")

    assert {:error, msg} =
             Tools.call(ctx, "routines.propose", %{
               "name" => "Cross-domain sweep",
               "prompt" => "Check personal inbox",
               "cron" => "0 9 * * *",
               "agent_slug" => chief.slug
             })

    assert msg =~ "personal domain"

    assert {:ok, proposed} =
             Tools.call(ctx, "routines.propose", %{
               "name" => "Cedar Jira and Slack sweep",
               "prompt" => "Check Jira blockers and Slack threads for Cedar.",
               "interval_hours" => 2,
               "delivery" => "own_thread",
               "reason" => "Catch urgent blockers every two hours"
             })

    assert %{
             hold_id: hold_id,
             hold: "h-" <> _,
             status: "pending",
             cron: "0 */2 * * *",
             agent: slug
           } = proposed

    assert slug == pm.slug

    hold = Holds.get(hold_id)
    assert hold.kind == :routine_proposal
    assert hold.status == :pending

    state = Attention.state(cards: [], agents: false, fleet: false)
    assert Enum.any?(state.routine_proposals, &(&1.data.hold.id == hold.id))
    assert Enum.any?(state.rows, &(&1.kind == :routine_proposal and &1.data.hold.id == hold.id))

    assert {:ok, approved} = Holds.approve(:owner, hold.id, note: "Only on weekdays.")
    assert approved.status == :approved
    schedule_id = approved.payload["schedule_id"]
    assert is_binary(schedule_id)

    schedule = Schedules.get(schedule_id)
    assert schedule.name == "Cedar Jira and Slack sweep"
    assert schedule.cron == "0 */2 * * *"
    assert schedule.agent_id == pm.id
    assert schedule.enabled == true
    assert schedule.next_run_at != nil

    assert eventually(fn ->
             FakeHarness.prompts(log)
             |> Enum.any?(fn prompt ->
               text = prompt["text"] || ""

               text =~ "[Ontic: routine approved]" and text =~ schedule_id and
                 text =~ "adds: Only on weekdays."
             end)
           end)
  end
end
