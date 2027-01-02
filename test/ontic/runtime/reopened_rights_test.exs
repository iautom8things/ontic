defmodule Ontic.Runtime.ReopenedRightsTest do
  # What the owner took back from an agent while its session had no process stays away when
  # that session opens again, on the version it first ran on.
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  alias Ontic.{Agents, Helpers, Projects, Repo, Runtime, Threads}
  alias Ontic.Runtime.{Records, Recovery}
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Watches.Deliver

  # An agent and a project of this test's own, which the seeds of other tests never see.
  setup do
    %{agent: agent, project: project} = env_pm!()
    %{agent: agent, project: project}
  end

  defp allow!(agent, autonomy) do
    {:ok, %{agent: agent}} = Agents.update_autonomy(:owner, agent.id, autonomy)
    agent
  end

  defp row!(agent, attrs) do
    version = Agents.current_version(agent)
    now = DateTime.utc_now()

    row =
      Records.create!(
        Map.merge(
          %{
            agent_id: agent.id,
            agent_version_id: version.id,
            kind: :chat,
            status: :idle,
            harness: :claude,
            model: "opus",
            profile: "personal",
            domain: :personal,
            project_id: agent.project_id,
            harness_session_id: "h-before",
            pointer: %{"id" => "h-before"},
            started_at: now
          },
          attrs
        )
      )

    running? = row.status == :running

    Repo.insert!(%Turn{
      session_id: row.id,
      seq: 1,
      by: :owner,
      started_at: DateTime.add(now, -60),
      ended_at: if(running?, do: nil, else: now),
      stop_reason: if(running?, do: nil, else: "end_turn")
    })

    row
  end

  defp wake!(row) do
    from = %{session_id: nil, via: "workers.notify"}
    :ok = Deliver.to_session(row.id, "The worker is idle.", from, "wake")
    assert Runtime.whereis(row.id)
  end

  defp launch(row), do: :sys.get_state(Runtime.whereis(row.id)).launch

  # The gate, the brief and the version on the row after the session opened again.
  defp assert_taken_back(row, key) do
    assert Rows.autonomy(row.id)[key] == false
    assert launch(row).autonomy[key] == false
    assert Repo.reload!(row).agent_version_id == row.agent_version_id
  end

  describe "a right taken back" do
    @describetag spec: "ontic.domains.req.autonomy_grants"

    test "stays away when a restart opens the session in place", %{agent: agent} do
      agent = allow!(agent, %{"slack_post" => true, "cross_domain" => true})
      row = row!(agent, %{status: :running})
      allow!(agent, %{"cross_domain" => true})

      launch = fn row -> Runtime.start_session(row.agent_id, resume: row) end
      assert [{row.id, :resumed}] == Recovery.run([row], launch)

      assert_taken_back(row, "slack_post")
      assert Rows.autonomy(row.id)["cross_domain"] == true
      refute launch(row).instructions =~ "Slack posts"
    end

    test "stays away when a message wakes the idle session", %{agent: agent} do
      agent = allow!(agent, %{"outside_agents" => true})
      row = row!(agent, %{})
      allow!(agent, %{})

      wake!(row)
      assert_taken_back(row, "outside_agents")
    end

    test "stays away as the agent's no over its project's yes", %{agent: agent, project: project} do
      {:ok, _} = Projects.update_autonomy(:owner, project.id, %{"routines_auto" => true})
      row = row!(agent, %{})
      allow!(agent, %{"routines_auto" => false})

      wake!(row)
      assert_taken_back(row, "routines_auto")
    end

    test "stays away from a helper that is picked up again", %{agent: agent} do
      # A template of this test's own: the seeded one is shared with every other test.
      {:ok, %{agent: template}} =
        Agents.create(:owner, %{
          slug: "reader-" <> env_slug(),
          name: "Reader",
          kind: :worker_template,
          harness: :claude,
          model: "opus",
          profile: "personal",
          permission: :ask
        })

      for status <- [:idle, :ended] do
        template = allow!(template, %{"jira_comment" => true})

        row =
          row!(template, %{
            kind: :helper,
            status: status,
            project_id: agent.project_id,
            harness_session_id: "h-#{status}"
          })

        allow!(template, %{})

        assert {:ok, id} = Runtime.start_session(template.id, kind: :helper, resume: row)
        assert id == row.id
        assert_taken_back(row, "jira_comment")
      end
    end
  end

  describe "Ask me picked while the session has no process" do
    @describetag spec: "ontic.runtime.floor.live_permission"

    test "holds for the agent's own chat and the helpers it asks", %{agent: agent} do
      {:ok, %{agent: agent}} =
        Agents.update(:owner, agent, %{permission: :run_free}, agent.version)

      row = row!(agent, %{mode: :gate_answered})
      {:ok, _} = Agents.update(:owner, agent, %{permission: :ask}, agent.version)

      wake!(row)
      assert launch(row).permission == :ask
      assert Helpers.permission(row) == :ask
    end

    test "holds for a thread", %{project: project} do
      {:ok, thread} = Threads.create(Repo.reload!(project), %{title: "Harbor plan"}, by: :owner)
      {:ok, thread} = Threads.update(thread, %{permission: :run_free}, by: :owner)
      agent = Agents.get(thread.agent_id)
      row = row!(agent, %{thread_id: thread.id, mode: :gate_answered})
      {:ok, _} = Threads.update(thread, %{permission: :ask}, by: :owner)

      wake!(row)
      assert launch(row).permission == :ask
      assert %Session{mode: :ask} = Repo.reload!(row)
    end

    test "leaves a session that runs free as it is", %{agent: agent} do
      {:ok, %{agent: agent}} =
        Agents.update(:owner, agent, %{permission: :run_free}, agent.version)

      row = row!(agent, %{})
      wake!(row)
      assert launch(row).permission == :run_free
    end
  end
end
