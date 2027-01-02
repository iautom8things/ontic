defmodule Ontic.Domains.StarterDomainsTest do
  # Starter domain defaults, runtime selection, instance parsing, and House
  # defaults without private profile or operator leakage.
  use Ontic.DataCase, async: true

  @moduletag :domains

  alias Ontic.{Domains, House, Instances}
  alias Ontic.Domains.ProfileDomain
  alias Ontic.Instances.Config
  alias Ontic.Runtime.Profiles
  alias OnticWeb.AgentLive.Grid

  @starter_id "0193a000-0000-7000-8000-000000000303"

  defp make_registry!(entries) do
    root = Ontic.TestTmp.dir!("starter-registry")

    for {harness, names} <- entries do
      dir = Path.join(root, "#{harness}-profiles")
      File.mkdir_p!(dir)
      profiles = Map.new(names, &{&1, %{"config_dir" => Path.join(root, &1)}})
      File.write!(Path.join(dir, "config.json"), Jason.encode!(%{"profiles" => profiles}))
    end

    root
  end

  defp set_starter!(opts) do
    Ontic.TestEnv.put(
      Config,
      Keyword.merge(
        [
          id: @starter_id,
          name: "starter-mac",
          domains: [:personal],
          seed_set: :starter,
          enabled_harnesses: [:claude, :codex],
          default_domain_focus: :personal
        ],
        opts
      )
    )
  end

  @tag spec: "ontic.domains.req.starter_no_private_profiles"
  test "Instances.Config parses starter seed_set and defaults personal-only focus to :personal" do
    assert {:ok, cfg} =
             Config.parse(
               %{
                 "id" => @starter_id,
                 "domains" => ["personal"],
                 "seed_set" => "starter",
                 "enabled_harnesses" => ["claude"]
               },
               "friend-mac"
             )

    assert cfg.seed_set == :starter
    assert cfg.domains == [:personal]
    assert cfg.default_domain_focus == :personal
    assert cfg.enabled_harnesses == [:claude]
    assert ProfileDomain.table(:starter) == []
    assert length(ProfileDomain.table(:home)) == 8
    assert length(ProfileDomain.table(:work)) == 8

    # Personal-only Home installs preserve their existing :all default focus
    assert {:ok, home_personal} =
             Config.parse(
               %{
                 "id" => @starter_id,
                 "domains" => ["personal"],
                 "seed_set" => "home",
                 "enabled_harnesses" => ["claude"]
               },
               "home-mac"
             )

    assert home_personal.default_domain_focus == :all

    Ontic.TestEnv.put(Config, id: @starter_id, domains: [:personal], seed_set: :home)
    assert Config.current().default_domain_focus == :all

    set_starter!(enabled_harnesses: [:claude, :antigravity])
    assert ProfileDomain.table() == []
    assert Domains.table() == []
    assert Grid.profiles(:claude, [{:claude, "default"}]) == ["default"]
    refute "work" in Grid.profiles(:claude, [{:claude, "default"}])
    refute "k3" in Grid.profiles(:claude, [{:claude, "default"}])
    refute "personal" in Grid.profiles(:claude, [{:claude, "default"}])

    # Antigravity never leaks hardcoded "personal" on starter hosts
    Ontic.TestEnv.put(Ontic.Ops.Health, shims: [])
    assert Profiles.list(:antigravity) == []

    shim_dir = Ontic.TestTmp.dir!("agy-shim")
    agy_shim = Path.join(shim_dir, "agy")
    File.write!(agy_shim, "#!/bin/sh\n")
    Ontic.TestEnv.put(Ontic.Ops.Health, shims: [agy_shim])
    # A file alone is no proof of native hook support. Explicit registry
    # hosts still discover the selected shim.
    assert Profiles.list(:antigravity) == []
    Ontic.TestEnv.put(Profiles, root: shim_dir)
    assert Profiles.list(:antigravity) == ["default"]

    # Home keeps Antigravity's "personal" profile
    # Home finds it on every host, under the same name
    assert Profiles.list(:antigravity) == ["default"]
  end

  @tag spec: "ontic.domains.req.starter_no_private_profiles"
  test "Domains.default_runtime/1 on starter ignores uninstalled private rows, honors enabled harness order, and allows explicit defaults" do
    root = make_registry!(claude: ~w(solo-claude), codex: ~w(solo-codex))
    set_starter!(enabled_harnesses: [:codex])
    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: root, check_installed: true)

    assert Instances.starter?()

    # One login serves everything, unmarked or marked with the other domain.
    for mark <- [nil, :work, :personal], project <- [:personal, :work, nil] do
      if mark, do: Domains.set_profile_domain(:owner, {:codex, "solo-codex"}, mark)
      assert {:ok, %{profile: "solo-codex"}} = Domains.default_runtime(project)
      assert Domains.agent_refusal(project, {:codex, "solo-codex"}) == nil
    end

    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "solo-claude"}, :personal)

    assert {:ok, %{harness: :codex, profile: "solo-codex", model: model}} =
             Domains.default_runtime(:personal)

    assert is_binary(model) and model != ""

    # With both enabled, enabled_harnesses order beats alphabetical DB order
    set_starter!(enabled_harnesses: [:claude, :codex])

    # Another tool's personal login is no other way to run Codex. Ontic itself, which picks
    # the tool too, still keeps personal text off the work login.
    {:ok, _} = Domains.set_profile_domain(:owner, {:codex, "solo-codex"}, :work)
    assert Domains.agent_refusal(:personal, {:codex, "solo-codex"}) == nil
    refute Domains.serves?(:personal, {:codex, "solo-codex"})
    {:ok, _} = Domains.set_profile_domain(:owner, {:codex, "solo-codex"}, :personal)

    assert {:ok, %{harness: :claude, profile: "solo-claude"}} =
             Domains.default_runtime(:personal)

    set_starter!(enabled_harnesses: [:codex, :claude])

    assert {:ok, %{harness: :codex, profile: "solo-codex"}} =
             Domains.default_runtime(:personal)

    # Explicit :defaults override is honored when installed
    Ontic.TestEnv.put(Ontic.Domains,
      defaults: %{personal: {:claude, "sonnet", "solo-claude"}}
    )

    assert {:ok, %{harness: :claude, model: "sonnet", profile: "solo-claude"}} =
             Domains.default_runtime(:personal)
  end

  @tag spec: "ontic.house.req.starter_defaults"
  test "House runs on Automatic, caps at 50 runs/day, and takes any profile of a starter" do
    root = make_registry!(claude: ~w(solo-unmapped solo-personal solo-work))
    set_starter!(enabled_harnesses: [:claude, :codex])
    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: root, check_installed: true)

    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "solo-personal"}, :personal)
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "solo-work"}, :work)

    automatic = %{harness: :claude, profile: "solo-personal", model: "haiku", saved?: false}
    assert [%{domain: :personal, saved: nil, now: ^automatic}] = House.settings()
    assert House.pick(:personal) == automatic
    assert House.cap() == 50

    for profile <- ~w(solo-unmapped solo-work solo-personal) do
      assert Enum.any?(House.choices_for(:personal), &(&1.profile == profile))
      assert :ok = House.save_pick(:personal, :claude, profile, "haiku")
      assert %{profile: ^profile, saved?: true} = House.pick(:personal)
    end

    assert :ok = House.save_picks(personal: :off)
    assert [%{turned_off?: true, saved: nil, now: nil}] = House.settings()
    assert House.pick(:personal) == nil
    assert :ok = House.save_picks(personal: :automatic)
    assert House.pick(:personal) == automatic

    # Explicit daily_cap override still works
    Ontic.TestEnv.put(Ontic.House, daily_cap: 25)
    assert House.cap() == 25

    # On Home, default cap is 500
    Ontic.TestEnv.put(Ontic.House, [])
    Ontic.TestEnv.put(Config, domains: [:work, :personal], seed_set: :home)
    assert House.cap() == 500
  end

  @tag spec: "ontic.house.req.starter_defaults"
  test "House has no Automatic on a starter without a signed-in Claude login" do
    root = make_registry!(claude: ~w(solo-claude), codex: ~w(solo-codex))
    set_starter!(enabled_harnesses: [:claude, :codex])
    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: root, check_installed: true)
    assert %{profile: "solo-claude"} = House.pick(:personal)

    account = %{name: nil, signed_in?: false, at: DateTime.utc_now()}
    Ontic.HostCatalog.put_for_test(%{accounts: %{{:claude, "solo-claude"} => account}})
    assert %{automatic: nil, now: nil} = House.setting(:personal)
  end

  @tag spec: ["ontic.house.req.starter_defaults", "ontic.house.req.domain_guard"]
  test "Automatic on a starter keeps personal text off a work login" do
    root = make_registry!(claude: ~w(solo-work), codex: ~w(solo-home))
    set_starter!(domains: [:work, :personal])
    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: root, check_installed: true)
    {:ok, _} = Domains.set_profile_domain(:owner, {:claude, "solo-work"}, :work)
    {:ok, _} = Domains.set_profile_domain(:owner, {:codex, "solo-home"}, :personal)

    assert %{profile: "solo-work", model: "haiku"} = House.pick(:work)
    assert House.pick(:personal) == nil
    assert House.pick(:personal, [{:codex, "solo-home"}]) == nil
  end
end
