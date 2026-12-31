defmodule Ontic.Domains.DomainsTest do
  # The marks as data and as defaults: the owner's profile table, default?/2 and
  # what an agent may pick by itself, over every profile and project pair.
  use Ontic.DataCase, async: true

  @moduletag :domains

  alias Ontic.{Agents, Domains, Ontology, Projects}
  alias Ontic.Domains.ProfileDomain
  alias Ontic.Ontology.Node
  alias Ontic.Sessions.Session

  @mapped [
    {:claude, "work"},
    {:claude, "k3"},
    {:claude, "personal"},
    {:codex, "work"},
    {:codex, "team"},
    {:codex, "personal"},
    {:grok, "personal"},
    {:antigravity, "default"}
  ]

  @marked_work [{:claude, "work"}, {:claude, "k3"}, {:codex, "work"}]

  setup do
    Ontology.Seeds.run!()
    :ok
  end

  @tag spec: "ontic.domains.req.profile_domains"
  @tag spec: "ontic.domains.req.agent_default"
  @tag spec: "ontic.domains.req.project_node_domains"
  test "the profile table, the defaults and project node domains follow the marks" do
    profiles = @mapped ++ [{:claude, "contractor"}]

    assert Enum.map(profiles, &Domains.domain_of/1) ==
             [:work, :work, :personal, :work, :personal, :personal, :personal, :personal, :work]

    stored = for row <- Repo.all(ProfileDomain), do: {row.harness, row.profile, row.domain}
    assert Enum.sort(stored) == Enum.sort(ProfileDomain.table())
    refute Domains.mapped?({:claude, "contractor"})

    {:ok, work} = Projects.create(:owner, %{name: "Allowed work", domain: :work})
    {:ok, personal} = Projects.create(:owner, %{name: "Allowed personal", domain: :personal})

    for profile <- profiles, target <- [work, personal, nil, :work, :personal] do
      domain = if is_atom(target), do: target, else: target.domain
      expected = domain == :work or profile not in @marked_work
      assert Domains.default?(target, profile) == expected

      # An agent takes one without a mark for work, and leaves it to the owner for personal.
      unsure? = domain == :personal and profile == {:claude, "contractor"}
      assert Domains.unsure?(target, profile, nil) == unsure?
      refusal = Domains.agent_refusal(target, profile)
      assert refusal == nil == (expected and not unsure?)
      if unsure?, do: assert(refusal =~ "is marked neither work nor personal. Only")
      # A login the calling session runs on itself is always fine.
      assert Domains.agent_refusal(target, profile, profile) == nil
      assert Domains.refusal(profile) == nil
    end

    {:ok, project} = Projects.create(:owner, %{name: "Changed project", domain: :work})
    {:ok, other} = Projects.create(:owner, %{name: "Other project", domain: :work})
    owned_repo = node!(project, "Owned repo node")
    shared_repo = node!(other, "Shared repo node")
    active = node!(project, "Active project node")
    retired = node!(project, "Retired project node")
    {:ok, _} = Ontology.retire_node(:owner, retired.id)
    {:ok, _} = Ontology.retire_node(:owner, owned_repo.id)

    assert {:ok, project} =
             Projects.update(:owner, project, %{domain: :personal, repo_node_id: owned_repo.id})

    assert Enum.map([project.node_id, owned_repo.id, active.id], &Repo.get!(Node, &1).domain) ==
             [:personal, :personal, :personal]

    assert Repo.get!(Node, retired.id).domain == :work

    assert {:ok, project} = Projects.update(:owner, project, %{repo_node_id: shared_repo.id})
    assert {:ok, _} = Projects.update(agent_actor(), project, %{domain: :work})
    assert Repo.get!(Node, active.id).domain == :work
    assert Repo.get!(Node, owned_repo.id).domain == :personal
    assert {:ok, _} = Projects.update(:owner, project, %{domain: :personal})
    assert Repo.get!(Node, shared_repo.id).domain == :work
  end

  defp node!(project, name) do
    {:ok, node} =
      Ontology.create_node(:owner, %{kind: "project", name: name, project_id: project.id})

    node
  end

  defp agent_actor do
    agent = Agents.get("chief-of-staff")
    version = Agents.current_version(agent)

    session =
      Repo.insert!(%Session{
        agent_id: agent.id,
        agent_version_id: version.id,
        kind: :chat,
        harness: version.harness,
        model: version.model,
        profile: version.profile,
        domain: Domains.domain_of({version.harness, version.profile}),
        project_id: agent.project_id,
        status: :running
      })

    {:agent, agent.id, session.id, 1}
  end
end
