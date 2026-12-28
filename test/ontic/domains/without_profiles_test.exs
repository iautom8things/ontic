defmodule Ontic.Domains.WithoutProfilesTest do
  # A host where the CLIs run without profiles names no login it does not have, and its
  # `default` has the host's own domain.
  # async: false -- sets AGENTIC_PROFILELESS, which every other test reads
  use Ontic.DataCase, async: false

  @moduletag :domains

  alias Ontic.Compat.HostDefaults
  alias Ontic.Domains
  alias Ontic.Domains.ProfileDomain
  alias Ontic.{Identity, Sources}
  alias OnticWeb.AgentLive.Grid
  alias OnticWeb.InstancesComponents

  @spec_id "ontic.domains.without_profiles"
  @host %{
    profileless?: true,
    profiles: %{claude: ["default"], codex: ["default"], antigravity: ["default"], grok: []},
    accounts: %{}
  }

  setup do
    before = System.get_env("AGENTIC_PROFILELESS")
    System.put_env("AGENTIC_PROFILELESS", "1")

    on_exit(fn ->
      if before,
        do: System.put_env("AGENTIC_PROFILELESS", before),
        else: System.delete_env("AGENTIC_PROFILELESS")
    end)

    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: Ontic.TestTmp.dir!("no-registry"))
    truncate_seeds!()
  end

  defp host!(domains, seed_set),
    do: Ontic.TestEnv.put(Ontic.Instances.Config, domains: domains, seed_set: seed_set)

  defp marks do
    for row <- Repo.all(ProfileDomain), into: %{}, do: {{row.harness, row.profile}, row.domain}
  end

  @tag spec: @spec_id
  test "the seeds write only the logins the host has, default with its one domain" do
    for {domains, seed_set, expected} <- [
          {[:work], :work,
           %{
             {:claude, "default"} => :work,
             {:codex, "default"} => :work,
             {:antigravity, "default"} => :work
           }},
          {[:personal], :home,
           %{
             {:claude, "default"} => :personal,
             {:codex, "default"} => :personal,
             {:antigravity, "default"} => :personal
           }},
          {[:work, :personal], :home, %{{:antigravity, "default"} => :personal}}
        ] do
      truncate_seeds!()
      host!(domains, seed_set)
      Domains.seed!(seed_set)
      assert marks() == expected
    end

    refute Domains.mapped?({:claude, "default"})
  end

  @tag spec: @spec_id
  test "stored rows stay, the owner's mark wins, and Settings and the grid show what is here" do
    host!([:work], :work)
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "default"}, :personal)
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "personal"}, :personal)
    {:ok, _} = Domains.set_profile_domain(:owner, {:grok, "personal"}, :personal)
    Domains.seed!(:work)

    assert %{
             {:claude, "default"} => :personal,
             {:claude, "personal"} => :personal,
             {:codex, "default"} => :work
           } = marks()

    domains = Domains.snapshot(nil)

    for harness <- [:claude, :codex, :antigravity] do
      card = InstancesComponents.profile_card(harness, @host, domains)
      assert Enum.map(card.rows, & &1.name) == ["default"]
    end

    assert InstancesComponents.profile_card(:grok, @host, domains).rows == []

    rows = Grid.rows(nil, [], @host)
    names = fn rows, harness -> Enum.map(Grid.find(rows, harness).profiles, & &1.name) end
    assert {names.(rows, :claude), names.(rows, :codex)} == {["default"], ["default"]}

    # An agent that was on an old name brings it back into no list.
    rows = Grid.rows(nil, [{:claude, "work"}], @host)
    assert names.(rows, :claude) == ["default"]
  end

  @tag spec: @spec_id
  test "no text names a login of the file, and nobody reads Jira who could not before" do
    host!([:work], :work)
    Ontic.TestEnv.put(:host_file, %{profile: "acme"})
    assert HostDefaults.profile() == "default"

    for text <- [
          Identity.jira_profile(),
          Identity.jira_refusal(),
          Identity.backfill_profile(),
          Ontic.Backfill.Work.reason_text(:login_expired)
        ],
        do: refute(text =~ ~r/acme|default/)

    reads? = fn profile, domain ->
      spec = %{"kind" => "jira", "key" => "ACME-1"}
      opts = [profile: profile, harness: :claude, scope: {:agent, domain}]
      Sources.read(spec, opts) != {:error, Identity.jira_refusal()}
    end

    # An unmarked default could read it for work, and the mark says the same.
    for seeded? <- [false, true] do
      if seeded?, do: Domains.seed!(:work)
      assert reads?.("default", :work)
      refute reads?.("work", :work)
      refute reads?.("acme", :work)
    end
  end
end
