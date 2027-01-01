defmodule Ontic.Instances.ConfigTest do
  # What this host is: the instance file and the fleet alias, and what a work
  # host changes in the domain rule, the seeds' row, the harness lists and
  # agent-made projects.
  use Ontic.DataCase, async: true

  @moduletag :projects

  alias Ontic.{Agents, Canary, Domains, Instances, Ontology}
  alias Ontic.Instances.Config
  alias OnticWeb.AgentLive.Grid

  @id "0193a000-0000-7000-8000-0000000000cc"

  defp work_host!(attrs \\ []) do
    Ontic.TestEnv.put(
      Config,
      Keyword.merge([id: @id, domains: [:work], seed_set: :work], attrs)
    )
  end

  describe "the instance file" do
    @tag spec: "ontic.platform.instance_config"
    test "fills the ports and the focus, reads agy as Antigravity, and refuses untrusted input" do
      assert {:ok, config} =
               Config.parse(
                 %{
                   "id" => @id,
                   "domains" => ["work"],
                   "seed_set" => "work",
                   "enabled_harnesses" => ["claude", "agy"]
                 },
                 "annex"
               )

      assert config == %{
               id: @id,
               name: "annex",
               domains: [:work],
               seed_set: :work,
               enabled_harnesses: [:claude, :antigravity],
               tailnet_opt_in: false,
               pg_port: 5432,
               browser_port: 4848,
               agent_port: 4849,
               default_domain_focus: :work,
               lifetime: :lasting
             }

      assert {:ok, %{default_domain_focus: :all, enabled_harnesses: all}} =
               Config.parse(
                 %{"id" => @id, "domains" => ["personal", "work"], "seed_set" => "home"},
                 "homebox"
               )

      assert all == [:claude, :codex, :antigravity, :grok]

      base = %{"id" => @id, "domains" => ["work"], "seed_set" => "work"}
      assert {:error, msg} = Config.parse(Map.put(base, "domains", ["work", "family"]), "annex")
      assert msg =~ "a domain other than"

      assert {:ok, %{lifetime: :temporary}} =
               Config.parse(Map.put(base, "lifetime", "temporary"), "annex")

      assert {:error, msg} = Config.parse(Map.put(base, "lifetime", "short"), "annex")
      assert msg =~ "lifetime other than"
    end
  end

  describe "a work host" do
    @tag spec: "ontic.domains.req.work_host_no_project"
    test "counts no project as work, so work is the default there" do
      work = {:claude, "work"}
      refute Domains.default?(nil, work)

      work_host!()
      assert Domains.default?(nil, work)
      assert {:ok, %{agent: agent}} = Agents.create(:owner, diagnose_like("helper-work"))
      assert agent.project_id == nil
    end

    @tag spec: "ontic.platform.enabled_harnesses"
    test "the canary and the Runs on grid list only the harnesses the host runs" do
      assert Canary.harnesses() == [:claude, :codex]

      work_host!(enabled_harnesses: [:claude])
      assert Canary.harnesses() == [:claude]

      host = %{profiles: %{}, checked_at: nil}
      assert [:claude] == for(row <- Grid.rows(nil, [], host), do: row.key)

      # An agent already on Codex keeps its harness on its page.
      assert [:claude, :codex] ==
               for(row <- Grid.rows(nil, [{:codex, "work"}], host), do: row.key)
    end
  end

  describe "the self row" do
    @tag spec: "ontic.platform.instances_local"
    test "a home host's seeds keep the self row's id and write nothing" do
      before = Instances.local!()
      agents = Repo.aggregate(Ontic.Agents.Agent, :count)

      :ok = Ontology.Seeds.run!()

      assert Instances.reconcile!() == before
      assert Instances.local!() == before
      assert before.name == Instances.name()
      assert Repo.aggregate(Ontic.Agents.Agent, :count) == agents
    end
  end

  defp diagnose_like(slug) do
    %{
      slug: slug,
      name: slug,
      kind: :chat,
      project_id: nil,
      instructions: "Answer the brief.",
      tools: ["status.*"],
      harness: :claude,
      model: "opus",
      profile: "work",
      permission: :run_free
    }
  end

  @tag spec: "ontic.platform.public_distribution"
  test "the public defaults start as Starter and name no project, profile, board or host" do
    public = Ontic.Compat.HostDefaults
    assert public.default_seed_set() == :starter
    assert public.secret_scanner() == Ontic.Secrets.Builtin
    assert public.seed_project() == nil

    for list <- [
          public.profiles(),
          public.boards(),
          public.known_hosts(),
          public.work_owners(),
          public.work_mounts(),
          public.work_skills(),
          public.mcpd_approved()
        ],
        do: assert(list == [])
  end
end
