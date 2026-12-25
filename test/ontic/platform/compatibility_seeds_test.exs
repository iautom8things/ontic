defmodule Ontic.Platform.CompatibilitySeedsTest do
  # Full fresh-seed and effective-launch compatibility verification for :home
  # (homebox) and :work (annex named-profile and profileless modes) from an
  # empty database with isolated OS environment variables.
  # async: false -- truncates baseline seeds and isolates OS env vars (AGENTIC_PROFILELESS, XDG_CONFIG_HOME, CLAUDE_CONFIG_DIR, CODEX_HOME) to verify :home and :work seed sets and full launch snapshots
  use Ontic.DataCase, async: false

  @moduletag :ops
  @moduletag :platform

  import Ontic.Repo.Dialect, only: [stored_id: 1]

  alias Ontic.{Agents, CompatibilityFixtures, Domains, Ontology, Pending, Projects}
  alias Ontic.Projects.Instance

  @env_vars ~w(AGENTIC_PROFILELESS XDG_CONFIG_HOME CLAUDE_CONFIG_DIR CODEX_HOME)

  setup do
    saved = Map.new(@env_vars, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(saved, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)
    end)

    truncate_seeds!()
    :ok
  end

  defp isolate_os_env!(fx, profileless_val) do
    System.put_env("AGENTIC_PROFILELESS", profileless_val)
    System.put_env("XDG_CONFIG_HOME", Path.join(fx.root, "xdg"))

    if profileless_val == "1" do
      # Set native profile directories explicitly inside fx.root because BEAM
      # caches System.user_home!/0 at VM startup; Profiles.native_profile/2
      # still returns env_home: nil so neither var is injected into child env.
      System.put_env("CLAUDE_CONFIG_DIR", Path.join(fx.root, "native-claude"))
      System.put_env("CODEX_HOME", Path.join(fx.root, "native-codex"))
    else
      System.delete_env("CLAUDE_CONFIG_DIR")
      System.delete_env("CODEX_HOME")
    end
  end

  defp persisted_self_row, do: Repo.one(from i in Instance, where: i.self)

  defp seeded_agent_summary do
    Agents.list()
    |> Enum.map(fn agent ->
      v = Agents.current_version(agent)

      {agent.slug,
       %{
         kind: agent.kind,
         harness: v.harness,
         profile: v.profile,
         permission: v.permission,
         has_look_tool?: "look.set_tokens" in (v.tools || []),
         builtin_tools: v.builtin_tools
       }}
    end)
    |> Map.new()
  end

  @tag spec: "ontic.platform.compatibility_fixtures"
  test "Home seed set installs exact eight agents, triage handover items, self instance, and matches pinned full launch snapshot" do
    fx = CompatibilityFixtures.home_fixture() |> CompatibilityFixtures.apply_env!()
    isolate_os_env!(fx, "0")

    assert :ok = Ontology.Seeds.run!()
    first = seeded_agent_summary()

    assert Map.keys(first) |> Enum.sort() == ~w(
      backfill-extractor
      chief-of-staff
      diagnose
      helper
      plain
      project-manager
      triage-pm
      worker
    )

    assert first["chief-of-staff"].profile == "personal"
    assert first["chief-of-staff"].permission == :run_free
    assert first["chief-of-staff"].has_look_tool?
    assert first["triage-pm"].profile == "work"
    assert first["triage-pm"].permission == :run_free
    assert first["backfill-extractor"].builtin_tools == false
    assert first["diagnose"].permission == :run_free
    assert first["plain"].permission == :run_free

    # Persisted self instance row (queried directly so missing seeds cannot self-heal)
    self_row = persisted_self_row()
    assert %Instance{} = self_row
    assert self_row.id == CompatibilityFixtures.home_instance_id()
    assert self_row.self == true
    assert self_row.name == "homebox"
    assert self_row.host == "homebox"
    assert self_row.domains == [:work, :personal]

    # Seeded triage project and open handover items (Write + Import)
    triage = Projects.get_by_slug("triage")
    assert %{slug: "triage", domain: :work, handover_from: "triage-chief"} = triage
    assert Domains.domain_of({:codex, "team"}) == :personal

    handover_steps =
      DateTime.utc_now()
      |> Pending.list_open(kind: :handover_step, project_id: triage.id)
      |> Enum.map(& &1.refs["step"])
      |> Enum.sort()

    assert handover_steps == ["archive", "questions"]

    # Second run writes nothing
    changes_before = Repo.aggregate(Ontic.Ledger.Change, :count)
    assert :ok = Ontology.Seeds.run!()
    assert Repo.aggregate(Ontic.Ledger.Change, :count) == changes_before
    assert seeded_agent_summary() == first

    # Full pinned snapshot including all five effective harness launches
    assert_private_import(fx)
    snap = CompatibilityFixtures.snapshot(fx)

    diffs =
      CompatibilityFixtures.diff_snapshots(CompatibilityFixtures.expected_home_snapshot(), snap)

    assert diffs == [], CompatibilityFixtures.format_diff(diffs)
  end

  @tag spec: "ontic.platform.compatibility_fixtures"
  test "Work-only seed set (named profiles) installs exact five work agents, self instance, omits Home rows, and matches pinned full launch snapshot" do
    fx = CompatibilityFixtures.work_only_fixture() |> CompatibilityFixtures.apply_env!()
    isolate_os_env!(fx, "0")

    assert :ok = Ontology.Seeds.run!()
    first = seeded_agent_summary()

    assert Map.keys(first) |> Enum.sort() == ~w(diagnose helper plain project-manager worker)
    assert Enum.all?(Map.values(first), &(&1.profile == "work"))
    assert Projects.get_by_slug("triage") == nil
    assert Pending.list_open(DateTime.utc_now(), kind: :handover_step) == []

    self_row = persisted_self_row()
    assert %Instance{} = self_row
    assert self_row.id == CompatibilityFixtures.work_instance_id()
    assert self_row.self == true
    assert self_row.name == "annex"
    assert self_row.host == "annex"
    assert self_row.domains == [:work]

    changes_before = Repo.aggregate(Ontic.Ledger.Change, :count)
    assert :ok = Ontology.Seeds.run!()
    assert Repo.aggregate(Ontic.Ledger.Change, :count) == changes_before
    assert seeded_agent_summary() == first

    assert_private_import(fx)
    snap = CompatibilityFixtures.snapshot(fx)
    expected = CompatibilityFixtures.expected_work_only_snapshot(profileless?: false)
    diffs = CompatibilityFixtures.diff_snapshots(expected, snap)
    assert diffs == [], CompatibilityFixtures.format_diff(diffs)
  end

  defp assert_private_import(fx) do
    alias Ontic.Settings.{Import, Resolve}
    config = Ontic.Instances.Config.current()
    before = Resolve.explain()
    assert {:ok, {change, revision}} = Import.keep_this_setup(:owner)
    refute Map.has_key?(Ontic.Settings.Revision.public_values(revision), "private")
    private = revision.values["private"]
    assert private["host"] == config.name
    assert private["seed_set"] == to_string(config.seed_set)
    assert private["profileless"] == fx.profileless?

    expected =
      case fx.kind do
        :home ->
          CompatibilityFixtures.expected_home_snapshot()

        :work_only ->
          CompatibilityFixtures.expected_work_only_snapshot(profileless?: fx.profileless?)
      end

    mappings =
      for {harness, name, domain} <- expected.domains.table,
          domain in expected.instance.local_domains do
        %{"harness" => to_string(harness), "name" => name, "domain" => to_string(domain)}
      end

    assert private["profiles"] == Enum.sort(mappings)

    exported = Resolve.export()
    assert exported["permission"] == "run_free"
    refute exported["sandbox"]
    assert exported["domains"] == Enum.map(config.domains, &to_string/1)
    assert exported["enabled_harnesses"] == Enum.map(config.enabled_harnesses, &to_string/1)
    assert exported["tailnet_opt_in"] == config.tailnet_opt_in
    refute Map.has_key?(exported, "private")
    diff = Resolve.diff(before, Resolve.explain())
    assert diff["permission"].after.value == "run_free"

    rows =
      Repo.query!("SELECT old FROM change_rows WHERE change_id = $1", [stored_id(change.id)]).rows

    assert length(rows) == 2

    assert :ok =
             CompatibilityFixtures.assert_no_raw_credentials!(
               [rows, Map.from_struct(change), exported, diff],
               [config.name | fx.secrets]
             )
  end
end
