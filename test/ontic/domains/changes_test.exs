defmodule Ontic.Domains.ChangesTest do
  # Changes that touch the domain rule. An agent's move of a project to work,
  # or of any profile's domain, waits as a field_change hold; its other
  # changes apply and report with Restore; the owner's apply at once; no save
  # pairs a personal project, or no project, with a work profile.
  use Ontic.DataCase, async: true

  @moduletag :domains

  alias Ontic.{Agents, Domains, Ontology, Pending, Projects}
  alias Ontic.Holds.Hold
  alias Ontic.Ontology.Node
  alias Ontic.Sessions.Session

  setup do
    Ontology.Seeds.run!()
    %{chief: session!("chief-of-staff")}
  end

  defp session!(slug) do
    agent = Agents.get(slug)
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

    {:agent, agent.id, session.id, 3}
  end

  defp open(kind), do: Pending.list_open(DateTime.utc_now(), kind: kind)

  describe "owner_only_fields" do
    @tag spec: "ontic.domains.req.owner_only_fields"
    test "an agent's move to work and its profile-domain change apply directly and report without holding",
         %{chief: chief} do
      {:ok, env} = Projects.create(:owner, %{name: "Agent env dom1", domain: :personal})

      assert {:ok, project} = Projects.update(chief, env, %{domain: :work})
      assert project.domain == :work
      assert Projects.get(env.id, as: :owner).domain == :work
      assert Repo.get!(Node, env.node_id).domain == :work

      assert {:ok, %{domain: :work}} =
               Domains.set_profile_domain(chief, {:codex, "team"}, :work)

      assert Domains.domain_of({:codex, "team"}) == :work
      assert Repo.all(Hold) == []
      assert [_ | _] = open(:agent_changed)
      assert [_ | _] = open(:report)
    end
  end

  describe "other_fields_act" do
    @tag spec: "ontic.domains.req.other_fields_act"
    test "an agent's move of a project to personal applies and reports", %{chief: chief} do
      {:ok, routing} = Projects.create(:owner, %{name: "Case routing dom", domain: :work})

      assert {:ok, %{domain: :personal}} = Projects.update(chief, routing, %{domain: :personal})
      assert Repo.get!(Node, routing.node_id).domain == :personal
      assert Repo.all(Hold) == []
      assert [item] = open(:agent_changed)

      assert item.refs == %{
               "project_id" => routing.id,
               "fields" => ["domain"],
               "from" => %{"domain" => "work"},
               "to" => %{"domain" => "personal"}
             }

      assert {:ok, %{domain: :work}} = Pending.restore(:owner, item.id)
      assert Pending.get(item.id).status == :settled
    end
  end

  @tag spec: "ontic.domains.req.agent_projects_personal"
  test "a project an agent creates honors explicit domain and defaults to the caller's domain",
       %{chief: chief} do
    assert {:ok, %{domain: :work}} =
             Projects.create(chief, %{name: "Garage cleanup dom", domain: :work})

    assert {:ok, %{domain: :personal}} =
             Projects.create(chief, %{name: "Garage default dom"})

    assert {:ok, %{domain: :work}} =
             Projects.create(:owner, %{name: "Vendor audit dom", domain: :work})
  end

  describe "saves_keep_rule" do
    @tag spec: "ontic.domains.req.saves_keep_rule"
    test "an agent save pairing a personal project with a work profile is refused" do
      u = System.unique_integer([:positive])

      {:ok, env} =
        Projects.create(:owner, %{name: "Agent env #{u}", slug: "env-#{u}", domain: :personal})

      {:ok, %{agent: env_pm}} =
        Agents.create(:owner, %{
          slug: "env-pm-#{u}",
          name: "Env PM",
          kind: :chat,
          project_id: env.id,
          harness: :claude,
          model: "opus",
          profile: "personal",
          permission: :ask
        })

      {:ok, %{agent: env_pm}} = Agents.update(:owner, env_pm, %{model: "sonnet"}, 1)

      assert {:error, {:domain_rule, "Work profiles never run personal projects."}} =
               Agents.update(:owner, env_pm, %{profile: "k3"}, 2)

      assert %{version: 2} = Agents.get("env-pm-#{u}")
      assert Agents.current_version(env_pm).profile == "personal"

      assert {:error, {:domain_rule, "An agent with no project reads both domains" <> _}} =
               Agents.update(:owner, Agents.get("chief-of-staff"), %{profile: "k3"}, 1)

      assert {:error, {:domain_rule, _}} =
               Agents.create(:owner, %{
                 slug: "no-project",
                 name: "No project",
                 kind: :chat,
                 harness: :codex,
                 model: "gpt",
                 profile: "work",
                 permission: :ask
               })
    end
  end
end
