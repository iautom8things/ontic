defmodule Ontic.Helpers.ReliabilityTest do
  use Ontic.RuntimeCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :runtime

  alias Ontic.{
    Agents,
    FakeHarness,
    Helpers,
    Paths,
    Pending,
    Projects,
    Repo,
    Threads,
    ToolsHelpers
  }

  alias Ontic.Jobs.HelperDeliver
  alias Ontic.Runtime.{Inbox, Launch, Records}

  defp helper_row!(s, parent_id, attrs) do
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
          status: :idle,
          parent_session_id: parent_id,
          started_at: DateTime.utc_now()
        },
        attrs
      )
    )
  end

  test "a council answers the thread that asked after it moved projects, and settles", %{
    seeded: s,
    log: log
  } do
    {:ok, thread} = Threads.create(s.triage, %{title: "Council parent"}, by: :owner)

    parent =
      ToolsHelpers.session!(Agents.get(thread.agent_id), %{
        thread_id: thread.id,
        project_id: s.triage.id,
        status: :ended
      })

    cid = Ecto.UUID.generate()

    seat1 =
      helper_row!(s, parent.id, %{
        status: :ended,
        council_id: cid,
        council_topic: "audit",
        council_position: 0,
        council_outcome: :answered
      })

    seat2 =
      helper_row!(s, parent.id, %{
        status: :idle,
        council_id: cid,
        council_topic: "audit",
        council_position: 1,
        council_outcome: :running
      })

    {:ok, other_project} =
      Projects.create(:owner, %{
        name: "Other #{System.unique_integer([:positive])}",
        slug: "other-#{System.unique_integer([:positive])}",
        domain: :personal
      })

    {:ok, _} =
      thread
      |> Ecto.Changeset.change(project_id: other_project.id)
      |> Repo.update()

    assert :ok = Helpers.finish_council_member(cid, seat2.id, {:answered, "Final answer"})

    assert Repo.reload!(seat1).council_outcome == :answered
    assert Repo.reload!(seat2).council_outcome == :answered
    assert Repo.reload!(seat2).status == :ended

    assert eventually(fn ->
             Enum.count(FakeHarness.prompts(log), &(&1["text"] =~ "Final answer")) == 1 and
               Ontic.Ops.Quiet.report().quiet
           end)
  end

  test "transient relaunch failure enqueues HelperDeliver instead of burying answer in ended parent",
       %{seeded: s, log: log} do
    parent = ToolsHelpers.session!(s.pm, %{status: :ended, end_reason: :idle})
    helper = helper_row!(s, parent.id, %{status: :ended})

    # Make relaunch transiently fail via missing shim dir.
    original_launch = Ontic.Env.get(Launch, [])

    put_env(
      Launch,
      Keyword.put(original_launch, :shim_dir, Ontic.TestTmp.dir!("helper-deliver-missing"))
    )

    assert is_nil(Helpers.deliver(parent.id, "Durable answer.", helper.id))

    # Must NOT bury answer into the ended parent's inbox.
    refute Repo.get_by(Inbox.Row, message_id: Helpers.answer_id(helper.id))
    assert [job] = all_enqueued(worker: HelperDeliver)

    # Restore valid shim; retry job delivers cleanly to a new live session.
    put_env(Launch, original_launch)
    assert :ok = perform_job(HelperDeliver, job.args)

    assert eventually(fn ->
             Enum.any?(
               FakeHarness.prompts(log),
               &(&1["session"] != parent.id and &1["text"] =~ "Durable answer.")
             )
           end)
  end

  # An ended parent whose harness cannot start, and the stored retry of the
  # answer for it, on its last try.
  defp stuck_answer!(s, inserted_at) do
    parent = ToolsHelpers.session!(s.pm, %{status: :ended, end_reason: :idle})
    helper = helper_row!(s, parent.id, %{status: :ended})
    launch = Ontic.Env.get(Launch, [])
    put_env(Launch, Keyword.put(launch, :shim_dir, Ontic.TestTmp.dir!("no-harness")))

    assert is_nil(Helpers.deliver(parent.id, "Opus answered:\n\nKept answer.", helper.id))
    assert [job] = all_enqueued(worker: HelperDeliver)

    job =
      job
      |> Ecto.Changeset.change(attempt: 9, inserted_at: inserted_at)
      |> Repo.update!()

    %{job: job, helper: helper, launch: launch}
  end

  defp undelivered(helper),
    do: Pending.open_for(:report, "message_id", Helpers.answer_id(helper.id))

  test "an answer whose tries ran out stays stored and arrives when the parent can start", %{
    seeded: s,
    log: log
  } do
    %{job: job, helper: helper, launch: launch} = stuck_answer!(s, DateTime.utc_now())

    Oban.drain_queue(queue: :delivery, with_scheduled: true)
    assert %{state: "scheduled"} = Repo.reload!(job)
    assert undelivered(helper) == []

    put_env(Launch, launch)
    Oban.drain_queue(queue: :delivery, with_scheduled: true)

    assert eventually(fn ->
             Enum.count(FakeHarness.prompts(log), &(&1["text"] =~ "Kept answer.")) == 1
           end)
  end

  test "an answer nobody could take for a day waits on the owner, once", %{seeded: s} do
    %{job: job, helper: helper} =
      stuck_answer!(s, DateTime.add(DateTime.utc_now(), -25, :hour))

    Oban.drain_queue(queue: :delivery, with_scheduled: true)
    assert %{state: "completed"} = Repo.reload!(job)

    assert [item] = undelivered(helper)
    assert item.refs["session_id"] == helper.id
    assert item.summary == "Opus answered. The thread that asked could not take it."

    assert :ok = perform_job(HelperDeliver, job.args, attempt: 10, inserted_at: job.inserted_at)
    assert [_one] = undelivered(helper)
  end

  test "an answer for an archived thread waits on the owner", %{seeded: s} do
    {:ok, thread} = Threads.create(s.triage, %{title: "Closed"}, by: :owner)

    parent =
      ToolsHelpers.session!(Agents.get(thread.agent_id), %{thread_id: thread.id, status: :ended})

    helper = helper_row!(s, parent.id, %{status: :ended})
    {:ok, _} = Threads.archive(thread)

    assert is_nil(Helpers.deliver(parent.id, "Too late.", helper.id))
    assert [_item] = undelivered(helper)
  end
end
