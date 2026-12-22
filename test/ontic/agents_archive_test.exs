defmodule Ontic.AgentsArchiveTest do
  use Ontic.DataCase, async: true

  @moduletag :agents

  alias Ontic.{Agents, Projects, Repo}

  defp fresh_agent!(opts \\ []) do
    u = System.unique_integer([:positive])
    slug = Keyword.get(opts, :slug, "arch-agent-#{u}")

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: slug,
        name: Keyword.get(opts, :name, "Archive Agent #{u}"),
        kind: Keyword.get(opts, :kind, :chat),
        project_id: Keyword.get(opts, :project_id),
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :ask
      })

    agent
  end

  @tag spec: [
         "ontic.agents.archive_lifecycle",
         "ontic.domains.req.archived_excluded_from_active_lists"
       ]
  test "owner can archive and unarchive a non-protected agent and default list omits it" do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{name: "AA #{u}", slug: "aa-#{u}", domain: :personal})

    agent = fresh_agent!(project_id: project.id)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Agents.Presence.topic())

    assert is_nil(agent.archived_at)
    assert Enum.any?(Agents.list(), &(&1.id == agent.id))
    assert Enum.any?(Agents.of_project(project.id), &(&1.agent.id == agent.id))

    {:ok, archived} = Agents.archive(:owner, agent)
    assert %DateTime{} = archived.archived_at
    assert_receive {:thread_changed, {:chat, slug}} when slug == agent.slug

    refute Enum.any?(Agents.list(), &(&1.id == agent.id))
    assert Enum.any?(Agents.list(include_archived: true), &(&1.id == agent.id))
    refute Enum.any?(Agents.of_project(project.id), &(&1.agent.id == agent.id))
    assert Agents.get(agent.slug).id == agent.id

    # Idempotent archive
    assert {:ok, ^archived} = Agents.archive(:owner, agent.slug)

    # Restore
    {:ok, restored} = Agents.unarchive(:owner, agent.slug)
    assert is_nil(restored.archived_at)
    assert_receive {:thread_changed, {:chat, slug}} when slug == agent.slug
    assert Enum.any?(Agents.list(), &(&1.id == agent.id))
    assert Enum.any?(Agents.of_project(project.id), &(&1.agent.id == agent.id))

    # Idempotent restore
    assert {:ok, ^restored} = Agents.unarchive(:owner, agent.id)
  end

  @tag spec: "ontic.agents.archive_lifecycle"
  test "protected seeded system agents and templates cannot be archived" do
    for slug <- ~w(chief-of-staff diagnose plain worker helper project-manager backfill-extractor) do
      agent = Agents.get(slug)
      assert agent, "expected seeded agent #{slug}"
      assert Agents.protected?(agent)
      assert {:error, :protected} = Agents.archive(:owner, agent)
      assert is_nil(Repo.reload!(agent).archived_at)
    end

    # Explicitly verify worker-template slug protection as well.
    assert Agents.protected?("worker-template")
    wt = fresh_agent!(slug: "worker-template", kind: :worker_template)
    assert Agents.protected?(wt)
    assert {:error, :protected} = Agents.archive(:owner, wt)
    assert is_nil(Repo.reload!(wt).archived_at)

    # Non-protected custom worker_template CAN be archived.
    custom_wt = fresh_agent!(kind: :worker_template)
    refute Agents.protected?(custom_wt)
    assert {:ok, %{archived_at: %DateTime{}}} = Agents.archive(:owner, custom_wt)
  end

  @tag spec: "ontic.agents.archive_lifecycle"
  test "only the owner can archive or unarchive agents" do
    agent = fresh_agent!()
    caller = {:agent, agent.id, Ecto.UUID.generate(), 1}

    assert {:error, :owner_only} = Agents.archive(caller, agent)
    assert is_nil(Repo.reload!(agent).archived_at)

    {:ok, archived} = Agents.archive(:owner, agent)
    assert {:error, :owner_only} = Agents.unarchive(caller, archived)
    assert %DateTime{} = Repo.reload!(agent).archived_at

    assert {:error, :not_found} = Agents.archive(:owner, "no-such-agent")
    assert {:error, :not_found} = Agents.unarchive(:owner, "no-such-agent")
  end
end
