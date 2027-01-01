defmodule Ontic.StartModelsTest do
  # The owner's model for new threads, against a test registry of logins: which agents follow it,
  # what goes before it, and that nothing changes without it. New workers are in
  # test/ontic/workers/pick_test.exs.
  use Ontic.DataCase, async: true, group: :logins

  @moduletag :agents
  @moduletag spec: "ontic.agents.follows_pick"

  alias Ontic.{Agents, Domains, HostCatalog, Projects, Repo, StartModels, Threads}
  alias Ontic.Threads.Thread

  setup do
    root = Ontic.TestTmp.dir!("start-registry")
    [work, home] = for kind <- ~w(work home), do: "#{kind}-#{Ecto.UUID.generate()}"

    for harness <- ~w(claude codex) do
      dir = Path.join(root, "#{harness}-profiles")
      File.mkdir_p!(dir)
      profiles = Map.new([work, home], &{&1, %{"config_dir" => Path.join(root, &1)}})
      File.write!(Path.join(dir, "config.json"), Jason.encode!(%{"profiles" => profiles}))

      {:ok, _} = Domains.set_profile_domain(:owner, {harness, work}, :work)
      {:ok, _} = Domains.set_profile_domain(:owner, {harness, home}, :personal)
    end

    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: root, check_installed: false)

    Ontic.TestEnv.put(Domains,
      defaults: %{work: {:claude, "opus", work}, personal: {:claude, "opus", home}}
    )

    {:ok, work: work, home: home}
  end

  defp project!(domain) do
    name = "Start #{System.unique_integer([:positive])}"
    {:ok, project} = Projects.create(:owner, %{name: name, domain: domain})
    {:ok, _pm} = Projects.Lead.ensure(:owner, project)
    Repo.reload!(project)
  end

  defp runs(%Thread{} = thread), do: {thread.harness, thread.profile, thread.model, thread.effort}

  defp new!(project, attrs \\ %{}) do
    {:ok, thread} = Threads.create(project, attrs, by: :owner)
    thread
  end

  defp pm(project), do: Agents.get(new!(project).agent_id)

  # What the project's agent says itself.
  defp definition(project) do
    version = project |> pm() |> Agents.current_version()
    {version.harness, version.profile, version.model, version.effort}
  end

  test "without a pick each thread runs on its agent's own model" do
    for domain <- [:work, :personal] do
      project = project!(domain)
      assert pm(project).follows_pick
      assert runs(new!(project)) == definition(project)
    end

    assert [%{saved: nil, now: nil}, %{saved: nil, now: nil}] = StartModels.settings()
  end

  test "a pick counts for the next thread of its domain, also in a project from before", %{
    work: work
  } do
    [at_work, at_home] = for domain <- [:work, :personal], do: project!(domain)
    before = new!(at_work)

    assert :ok = StartModels.save_picks(work: {:codex, work, "gpt-6-luna", "high"})
    assert runs(new!(at_work)) == {:codex, work, "gpt-6-luna", :high}
    assert runs(new!(at_home)) == definition(at_home)
    assert runs(Repo.reload!(before)) == definition(at_work)

    # What the thread names itself goes first.
    named = %{harness: :claude, profile: work, model: "sonnet"}
    assert {:claude, ^work, "sonnet", _} = runs(new!(at_work, named))

    assert :ok = StartModels.save_picks(work: :automatic)
    assert runs(new!(at_work)) == definition(at_work)
  end

  test "a login that cannot run gives way to the agent's own model", %{work: work} do
    project = project!(:work)
    assert :ok = StartModels.save_picks(work: {:codex, work, "gpt-6-luna"})
    account = %{name: nil, signed_in?: false, at: DateTime.utc_now()}
    HostCatalog.put_for_test(%{accounts: %{{:codex, work} => account}})

    assert %{saved: %{model: "gpt-6-luna"}, now: nil, why: why} = StartModels.setting(:work)
    assert why == "Codex #{work} is signed out."
    assert runs(new!(project)) == definition(project)
  end

  test "a change by hand gives an agent its own model until it follows again", %{work: work} do
    project = project!(:work)
    agent = pm(project)
    assert :ok = StartModels.save_picks(work: {:codex, work, "gpt-6-luna"})

    # Neither its instructions nor a login that Ontic chose are such a change.
    update = fn attrs, opts ->
      agent = Agents.get(agent.id)
      {:ok, %{agent: agent}} = Agents.update(:owner, agent, attrs, agent.version, opts)
      agent
    end

    assert update.(%{instructions: "Mind the tides."}, []).follows_pick
    assert update.(%{model: "haiku"}, by_hand: false).follows_pick
    assert {:codex, _, _, _} = runs(new!(project))

    agent = update.(%{model: "sonnet"}, [])
    refute agent.follows_pick
    assert runs(new!(project)) == definition(project)

    assert {:ok, %{follows_pick: true}} = StartModels.follow(agent)
    assert {:codex, _, _, _} = runs(new!(project))
    assert {:ok, %{follows_pick: false}} = StartModels.follow(Agents.get(agent.id), false)
    assert runs(new!(project)) == definition(project)
  end

  test "an agent that the owner made has its own, with a project or none", %{work: work} do
    slug = "tide-#{System.unique_integer([:positive])}"
    attrs = %{slug: slug, name: "Tide", kind: :chat, permission: :ask}
    attrs = Map.merge(attrs, %{harness: :claude, profile: work, model: "opus"})
    {:ok, %{agent: agent}} = Agents.create(:owner, attrs)
    refute agent.follows_pick

    before = StartModels.counts().work
    assert :ok = StartModels.save_picks(work: {:codex, work, "gpt-6-luna"})
    {:ok, thread} = Threads.create_standalone(%{agent: slug}, by: :owner)
    assert runs(thread) == {:claude, work, "opus", nil}

    {:ok, _} = StartModels.follow(agent)
    {:ok, thread} = Threads.create_standalone(%{agent: slug}, by: :owner)
    assert {:codex, ^work, "gpt-6-luna", nil} = runs(thread)
    assert StartModels.counts().work == %{follow: before.follow + 1, own: before.own - 1}
  end

  test "a pick takes only a login of its domain and an effort of its model", %{
    work: work,
    home: home
  } do
    assert {:error, "That profile is not one" <> _} =
             StartModels.save_picks(work: {:claude, home, "opus"})

    assert {:error, "That model has no such effort level."} =
             StartModels.save_picks(work: {:claude, work, "opus", "ultra"})

    assert StartModels.setting(:work).saved == nil
  end
end
