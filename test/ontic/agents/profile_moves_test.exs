defmodule Ontic.Agents.ProfileMovesTest do
  # Agents and threads on a profile this machine does not have, against a
  # registry of the test's own. Grok, since no seeded agent runs on it.
  use Ontic.RuntimeCase, async: true

  @moduletag :agents

  alias Ontic.Agents.ProfileMoves
  alias Ontic.{Agents, Domains, Projects, Threads}

  setup do
    Ontic.TestEnv.put(Ontic.Instances.Config,
      domains: [:personal],
      seed_set: :starter,
      enabled_harnesses: [:grok]
    )

    {:ok, _} = Domains.set_profile_domain(:owner, {:grok, "gone"}, :personal)
    %{project: project} = env_pm!()
    %{project: project}
  end

  defp here!(names) do
    root = Ontic.TestTmp.dir!("moves-registry")
    File.mkdir_p!(Path.join(root, "grok-profiles"))
    profiles = Map.new(names, &{&1, %{"config_dir" => Path.join(root, &1)}})

    File.write!(
      Path.join(root, "grok-profiles/config.json"),
      Jason.encode!(%{profiles: profiles})
    )

    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: root)
  end

  defp agent!(project) do
    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "mover-#{System.unique_integer([:positive])}",
        name: "Mover",
        kind: :chat,
        project_id: project && project.id,
        harness: :grok,
        model: "grok-4.7",
        profile: "gone",
        permission: :ask
      })

    agent
  end

  defp profile(agent),
    do: agent.id |> Agents.get() |> Agents.current_version() |> Map.get(:profile)

  @tag spec: "ontic.agents.profile_moves"
  test "an agent and its threads move only once the profile here has the same domain" do
    here!(["solo"])
    agent = agent!(nil)
    {:ok, thread} = Threads.create_standalone(%{agent: agent}, by: :owner)

    ProfileMoves.run()
    assert profile(agent) == "gone"
    assert Threads.get(thread.id).profile == "gone"

    {:ok, _} = Domains.set_profile_domain(:owner, {:grok, "solo"}, :personal)
    ProfileMoves.run()
    assert profile(agent) == "solo"
    assert Threads.get(thread.id).profile == "solo"

    # A second run finds nothing to do.
    version = Agents.get(agent.id).version
    ProfileMoves.run()
    assert Agents.get(agent.id).version == version
  end

  @tag spec: "ontic.agents.profile_moves"
  test "a project that shares work profiles moves to one, and any other project stays",
       %{project: project} do
    here!(["solo"])
    agent = agent!(project)

    ProfileMoves.run()
    assert profile(agent) == "gone"

    {:ok, _} = Projects.update(:owner, project, %{allow_work_profiles: true})
    ProfileMoves.run()
    assert profile(agent) == "solo"
    refute Domains.mapped?({:grok, "solo"})
  end

  @tag spec: "ontic.agents.profile_moves"
  test "with a choice of profiles, or none, nothing moves" do
    {:ok, _} = Domains.set_profile_domain(:owner, {:grok, "solo"}, :personal)
    agent = agent!(nil)

    for names <- [["solo", "other"], []] do
      here!(names)
      ProfileMoves.run()
      assert profile(agent) == "gone"
    end
  end
end
