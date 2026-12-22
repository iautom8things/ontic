defmodule Ontic.Helpers.ReliabilityTest do
  use Ontic.RuntimeCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :runtime

  alias Ontic.{
    Agents,
    FakeHarness,
    Helpers,
    Paths,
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

  test "council settles final seat and clears Ops.Quiet when parent thread moved projects", %{
    seeded: s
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
    assert Ontic.Ops.Quiet.report().quiet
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
end
