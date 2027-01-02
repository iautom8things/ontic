defmodule Ontic.Ontology.StarterSeedsTest do
  # Verifies two-phase starter seeding, seed-order isolation, owner-edit
  # preservation, and strict idempotency across :starter, :home, and :work
  # seed sets from an empty database.
  # async: false -- truncates baseline seeds to test starter, home, and work seed sets from scratch
  use Ontic.DataCase, async: false

  @moduletag :ontology

  alias Ontic.{Agents, Backfill, Domains, Instances, Ontology, Pending, Projects}
  alias Ontic.Backfill.{Chunk, Extractor}
  alias Ontic.Domains.ProfileDomain
  alias Ontic.Ontology.{Kind, LinkKind}
  alias Ontic.Projects.Lead
  alias Ontic.Runtime.Profiles
  alias OnticWeb.AgentLive.Grid

  @starter_id "0193a000-0000-7000-8000-000000000303"
  @home_id "0193a000-0000-7000-8000-000000000101"

  @forbidden_strings ~w(
    needs-owner
    triage-pm
    triage-chief
    /implement
  )

  setup do
    truncate_seeds!()
    :ok
  end

  defp make_registry!(entries) do
    root = Ontic.TestTmp.dir!("starter-seed-registry")

    for {harness, names} <- entries do
      dir = Path.join(root, "#{harness}-profiles")
      File.mkdir_p!(dir)
      profiles = Map.new(names, &{&1, %{"config_dir" => Path.join(root, &1)}})
      File.write!(Path.join(dir, "config.json"), Jason.encode!(%{"profiles" => profiles}))
    end

    root
  end

  defp configure_starter!(opts \\ []) do
    {profiles_opts, instance_opts} = Keyword.pop(opts, :profiles, check_installed: false)

    Ontic.TestEnv.put(
      Ontic.Instances.Config,
      Keyword.merge(
        [
          id: @starter_id,
          name: "starter-mac",
          domains: [:personal],
          seed_set: :starter,
          enabled_harnesses: [:claude, :codex],
          default_domain_focus: :personal
        ],
        instance_opts
      )
    )

    Ontic.TestEnv.put(Ontic.Runtime.Profiles, profiles_opts)
  end

  defp assert_clean_starter_agent!(agent) do
    v = Agents.current_version(agent)

    blob =
      [
        agent.slug,
        agent.name,
        v.instructions || "",
        v.profile || "",
        Enum.join(v.mcpd_mounts || [], " "),
        Enum.join(v.skills || [], " ")
      ]
      |> Enum.join("\n")
      |> String.downcase()

    for forbidden <- @forbidden_strings do
      refute String.contains?(blob, forbidden),
             "starter agent #{agent.slug} contained forbidden string #{inspect(forbidden)}"
    end

    assert (v.mcpd_mounts || []) == []
    assert (v.skills || []) == []
  end

  @tag spec: "ontic.ontology.req.starter_vocabulary_phase"
  @tag spec: "ontic.domains.req.starter_no_private_profiles"
  test "phase 1 on starter seeds only self instance and ontology vocabulary with zero private profiles or agents" do
    configure_starter!()

    assert Instances.starter?()
    assert :ok = Ontology.Seeds.run!()

    assert Repo.aggregate(Kind, :count) == length(Ontology.Seeds.kind_keys())
    assert Repo.aggregate(LinkKind, :count) == length(Ontology.Seeds.link_kind_keys())
    assert Repo.aggregate(ProfileDomain, :count) == 0
    assert Agents.list() == []
    assert Projects.get_by_slug("triage") == nil
    assert Pending.list_open(DateTime.utc_now()) == []
    assert {:error, {:no_allowed_profile, :personal}} = Domains.default_runtime(:personal)

    # Empty starter DB with Antigravity enabled exposes no hardcoded "personal" profile in Grid
    configure_starter!(enabled_harnesses: [:claude, :antigravity])
    Ontic.TestEnv.put(Ontic.Ops.Health, shims: [])

    snapshot = %{
      checked_at: DateTime.utc_now(),
      profileless?: false,
      profiles: %{
        claude: [],
        codex: [],
        antigravity: Profiles.list(:antigravity),
        grok: []
      },
      skills: [],
      skills_root: nil,
      skills_error: nil,
      mounts: [],
      mounts_error: nil,
      mcpd_off?: false,
      scanning?: false,
      stalled: nil
    }

    agy_row = Grid.rows(nil, [], snapshot) |> Grid.find(:antigravity)
    assert agy_row.profiles == []

    configure_starter!()

    # Strictly idempotent on repeated boot, and direct Agents.Seeds.run!/1 is a no-op on starter
    changes_before = Repo.aggregate(Ontic.Ledger.Change, :count)
    assert :ok = Ontology.Seeds.run!()
    assert :ok = Agents.Seeds.run!(nil)
    assert Agents.list() == []
    assert Repo.aggregate(Ontic.Ledger.Change, :count) == changes_before
  end

  @tag spec: "ontic.agents.starter_activation"
  test "phase 2 activates six starter agents in ask mode, skips extractor on Codex, resists legacy upgrades, and keeps owner edits" do
    configure_starter!()
    assert :ok = Ontology.Seeds.run!()

    # Refuses disabled harnesses and unserved domains
    assert {:error, {:harness_disabled, :grok}} =
             Agents.Seeds.activate_starter(harness: :grok, profile: "default")

    assert {:error, {:domain_not_served, :work}} =
             Agents.Seeds.activate_starter(harness: :codex, profile: "default", domain: :work)

    # Codex does not support tool-free extraction, so extractor_capable?: true omits backfill-extractor
    assert {:ok, result} =
             Agents.Seeds.activate_starter(
               harness: :codex,
               profile: "default",
               extractor_capable?: true
             )

    assert result.extractor_activated? == false

    assert Enum.sort(result.created) ==
             ~w(chief-of-staff helper operator plain project-manager worker)

    assert result.existing == []

    # Only the chosen account is mapped in profile_domains
    assert Domains.mapped() == [{:codex, "default"}]
    assert Domains.domain_of({:codex, "default"}) == :personal

    # Every starter agent defaults to :ask, zero mounts, zero employer/operator strings
    agents = Agents.list()

    assert Enum.map(agents, & &1.slug) |> Enum.sort() ==
             ~w(chief-of-staff helper operator plain project-manager worker)

    for agent <- agents do
      v = Agents.current_version(agent)
      assert v.harness == :codex
      assert v.profile == "default"
      assert v.permission == :ask
      assert_clean_starter_agent!(agent)
    end

    assert Agents.current_version(Agents.get("worker")).instructions =~ "human"
    refute Agents.current_version(Agents.get("worker")).instructions =~ "needs-human"

    # Backfill handles absent backfill-extractor gracefully on Codex-only starter installs
    {:ok, bf_project} =
      Projects.create(:owner, %{
        slug: "codex-only-app",
        name: "Codex Only App",
        domain: :personal
      })

    assert :extractor in Backfill.missing(bf_project)
    assert Backfill.message(:extractor) =~ "reads with Claude"
    assert Backfill.extractor_runtime(bf_project) == nil
    assert Backfill.profile_label(bf_project) == "No extractor"
    assert {:error, :no_extractor} = Extractor.start(nil, %Chunk{project_id: bf_project.id})

    # Second activation AND subsequent Ontology.Seeds.run!/0 write nothing and never flip the Operator to :run_free
    changes_before = Repo.aggregate(Ontic.Ledger.Change, :count)

    assert {:ok, %{created: [], existing: existing}} =
             Agents.Seeds.activate_starter(harness: :codex, profile: "default")

    assert Enum.sort(existing) ==
             ~w(chief-of-staff helper operator plain project-manager worker)

    assert :ok = Ontology.Seeds.run!()
    assert Repo.aggregate(Ontic.Ledger.Change, :count) == changes_before
    assert Agents.current_version(Agents.get("operator")).permission == :ask

    # Owner edits survive repeated seeds and re-activation
    chief = Agents.get("chief-of-staff")

    {:ok, _} =
      Agents.update(
        :owner,
        chief,
        %{instructions: "Keep notes terse.", tools: ["status.*"]},
        chief.version
      )

    changes_after_edit = Repo.aggregate(Ontic.Ledger.Change, :count)
    assert :ok = Ontology.Seeds.run!()

    assert {:ok, %{created: []}} =
             Agents.Seeds.activate_starter(harness: :codex, profile: "default")

    assert Repo.aggregate(Ontic.Ledger.Change, :count) == changes_after_edit

    chief_now = Agents.get("chief-of-staff")
    assert Agents.current_version(chief_now).instructions == "Keep notes terse."
    assert Agents.current_version(chief_now).tools == ["status.*"]
  end

  @tag spec: "ontic.agents.starter_activation"
  test "phase 2 activates tool-free backfill-extractor on Claude only when extractor_capable?: true" do
    configure_starter!()
    assert :ok = Ontology.Seeds.run!()

    # With extractor_capable?: false (default), even Claude omits backfill-extractor
    assert {:ok, first} =
             Agents.Seeds.activate_starter(
               harness: :claude,
               profile: "default",
               extractor_capable?: false
             )

    assert first.extractor_activated? == false
    assert Agents.get("backfill-extractor") == nil

    # Enabling extractor_capable?: true later adds only backfill-extractor (with trimmed custom model)
    assert {:ok, result} =
             Agents.Seeds.activate_starter(
               harness: :claude,
               profile: "default",
               extractor_capable?: true,
               extractor_model: "  sonnet  "
             )

    assert result.extractor_activated? == true
    assert result.created == ["backfill-extractor"]

    assert Enum.sort(result.existing) ==
             ~w(chief-of-staff helper operator plain project-manager worker)

    extractor = Agents.get("backfill-extractor")
    v = Agents.current_version(extractor)
    assert extractor.kind == :system
    assert extractor.project_id == nil
    assert v.harness == :claude
    assert v.model == "sonnet"
    assert v.profile == "default"
    assert v.builtin_tools == false
    assert v.permission == :ask
    assert v.tools == ["archive.*", "candidates.*"]
    assert_clean_starter_agent!(extractor)
  end

  @tag spec: "ontic.agents.project_lead"
  test "Projects.Lead.ensure/3 on starter creates clean ask-mode PMs with zero work mounts or operator strings for both personal and work projects" do
    configure_starter!(domains: [:work, :personal])
    assert :ok = Ontology.Seeds.run!()
    assert {:ok, _} = Agents.Seeds.activate_starter(harness: :claude, profile: "default")

    {:ok, personal_project} =
      Projects.create(:owner, %{slug: "demo-app", name: "Demo App", domain: :personal})

    assert {:ok, personal_lead} = Lead.ensure(:owner, personal_project)

    pv = Agents.current_version(personal_lead)
    assert pv.permission == :ask
    assert pv.mcpd_mounts == []
    assert pv.skills == []
    assert pv.instructions =~ "You are the project manager for Demo App."
    assert pv.instructions =~ "Do not ask the owner:"
    assert pv.instructions =~ "human label"
    refute pv.instructions =~ "needs-human"
    refute pv.instructions =~ "{{"
    assert_clean_starter_agent!(personal_lead)

    {:ok, work_project} =
      Projects.create(:owner, %{slug: "client-app", name: "Client App", domain: :work})

    assert {:ok, work_lead} = Lead.ensure(:owner, work_project)

    wv = Agents.current_version(work_lead)
    assert wv.permission == :ask
    assert wv.mcpd_mounts == []
    assert wv.skills == []
    assert wv.instructions =~ "You are the project manager for Client App."
    assert wv.instructions =~ "Do not ask the owner:"
    assert wv.instructions =~ "human label"
    refute wv.instructions =~ "needs-human"
    refute wv.instructions =~ "{{"
    assert_clean_starter_agent!(work_lead)
  end

  @tag spec: ["ontic.agents.starter_activation", "ontic.agents.project_lead"]
  test "the templates that host.json names are made in Run free, and a later pick stays" do
    configure_starter!()
    Ontic.TestEnv.put(:host_defaults, Ontic.Compat.HostDefaults)

    # A slug that is no template, or none at all, changes nothing.
    Ontic.TestEnv.put(:host_file, %{
      starter_run_free: ~w(worker helper project-manager plain wroker)
    })

    assert :ok = Ontology.Seeds.run!()
    assert {:ok, _} = Agents.Seeds.activate_starter(harness: :codex, profile: "default")
    permission = &Agents.current_version(Agents.get(&1)).permission

    assert for(slug <- ~w(worker helper project-manager), do: permission.(slug)) ==
             ~w(run_free run_free run_free)a

    assert for(slug <- ~w(chief-of-staff plain operator), do: permission.(slug)) ==
             ~w(ask ask ask)a

    lead = fn slug ->
      {:ok, project} = Projects.create(:owner, %{slug: slug, name: slug, domain: :personal})
      {:ok, lead} = Lead.ensure(:owner, project)
      permission.(lead.slug)
    end

    assert lead.("free-app") == :run_free

    for slug <- ~w(worker project-manager),
        do: {:ok, _} = Agents.update(:owner, slug, %{permission: :ask}, 1)

    assert :ok = Ontology.Seeds.run!()
    assert {:ok, _} = Agents.Seeds.activate_starter(harness: :codex, profile: "default")
    assert {permission.("worker"), permission.("project-manager")} == {:ask, :ask}
    assert lead.("asking-app") == :ask
  end

  @tag spec: "ontic.agents.starter_activation"
  test "Home seed set refuses activate_starter, stays idempotent, keeps codex/team Personal, and preserves owner edits" do
    Ontic.TestEnv.put(Ontic.Instances.Config,
      id: @home_id,
      name: "homebox",
      domains: [:work, :personal],
      seed_set: :home,
      enabled_harnesses: [:claude, :codex, :antigravity, :grok]
    )

    assert {:error, :not_starter} =
             Agents.Seeds.activate_starter(harness: :claude, profile: "default")

    assert :ok = Ontology.Seeds.run!()
    assert Domains.domain_of({:codex, "team"}) == :personal

    chief = Agents.get("chief-of-staff")

    {:ok, _} =
      Agents.update(:owner, chief, %{instructions: "Custom chief instructions."}, chief.version)

    changes_before = Repo.aggregate(Ontic.Ledger.Change, :count)

    assert :ok = Ontology.Seeds.run!()
    assert Repo.aggregate(Ontic.Ledger.Change, :count) == changes_before
    assert Domains.domain_of({:codex, "team"}) == :personal

    assert Agents.current_version(Agents.get("chief-of-staff")).instructions ==
             "Custom chief instructions."
  end

  defp ready_starter! do
    configure_starter!(profiles: [check_installed: true])
    Ontology.Seeds.run!()

    Ontic.HostCatalog.put_for_test(%{
      profiles: %{codex: ["default"]},
      readiness: %{harnesses: %{codex: %{ready: true, modes: [:ask]}}}
    })
  end

  @tag spec: "ontic.runtime.session.req.standalone_threads"
  @tag spec: "ontic.agents.starter_activation"
  test "the first local owner thread activates personal Ask once" do
    ready_starter!()
    pair = {:codex, "default"}
    assert {:ok, _} = Domains.set_profile_disabled(:owner, pair, true)
    assert {:ok, _} = Domains.set_profile_note(:owner, pair, "Starter")
    refute Ontic.Threads.standalone_domain()
    assert {:ok, _} = Domains.set_profile_disabled(:owner, pair, false)
    refute Domains.mapped?(pair)
    assert {:error, :no_agent} = Ontic.Threads.create_standalone()
    assert {:error, :no_agent} = Ontic.Threads.create_standalone(%{agent: "missing"}, by: :owner)
    assert Agents.list() == []
    assert {:ok, thread} = Ontic.Threads.create_standalone(%{}, by: :owner)
    assert thread.permission == :ask
    assert thread.agent_id == Agents.get("plain").id
    assert Domains.mapped() == [{:codex, "default"}]
    assert Ontic.Threads.domain(thread) == :personal
    assert {:ok, next} = Ontic.Threads.create_standalone(%{}, by: :owner)
    assert next.agent_id == thread.agent_id
    refute next.id == thread.id
  end

  @tag spec: "ontic.runtime.session.req.standalone_threads"
  test "the owner's thread in a project with no lead opens with the plain agent" do
    ready_starter!()
    {:ok, shop} = Projects.create(:owner, %{slug: "shop", name: "Shop", domain: :personal})
    login = Ontic.HostCatalog.snapshot()

    Ontic.HostCatalog.put_for_test(%{readiness: %{harnesses: %{codex: %{ready: false}}}})
    assert {:error, :no_agent} = Ontic.Threads.create(shop, %{}, by: :owner)
    assert Agents.list() == []

    Ontic.HostCatalog.put_for_test(login)
    assert {:error, :no_pm} = Ontic.Threads.create(shop, %{}, by: :agent)
    assert {:ok, thread} = Ontic.Threads.create(shop, %{}, by: :owner)
    assert {thread.project_id, thread.agent_id} == {shop.id, Agents.get("plain").id}
    assert Repo.reload!(shop).lead_agent_id == nil
  end

  @tag spec: "ontic.web.shell.req.diagnose_thread"
  test "a new install makes the Operator with its first agents, on a login that is ready" do
    ready_starter!()
    login = Ontic.HostCatalog.snapshot()
    Ontic.HostCatalog.put_for_test(%{readiness: %{harnesses: %{codex: %{ready: false}}}})
    assert {:error, :no_agent} = Ontic.Threads.with_first_agent(&{:ok, &1})
    Ontic.HostCatalog.put_for_test(login)
    assert {:ok, %{slug: "plain"}} = Ontic.Threads.with_first_agent(&{:ok, &1})
    assert %{archived_at: nil} = Agents.get("operator")
  end

  @tag spec: "ontic.agents.starter_activation"
  @tag spec: "ontic.workers.prompt_workers"
  test "a worker started over a link before the first thread makes the first agents" do
    Ontic.FleetStub.use_stub!()
    Ontic.FleetStub.link!("annex")
    ready_starter!()
    # No free slot, so the start ends as a queued row without a worktree.
    Ontic.TestEnv.put(Ontic.Workers, cap: 0)
    repo = Path.join(Ontic.TestTmp.dir!("first-worker"), "api")
    File.mkdir_p!(Path.join(repo, ".git"))
    on_exit(&Ontic.Repos.Catalog.reset!/0)

    :ok =
      Ontic.Repos.Catalog.put_for_test(%{
        repo_key: "octocat/api",
        remote_owner: "octocat",
        basename: "api",
        display_name: "api",
        path: repo,
        alternate_paths: [],
        domain: :personal,
        domain_source: :domain_rule,
        bw_listed?: false,
        last_activity_at: DateTime.utc_now()
      })

    caller =
      Ontic.Workers.remote_caller({:remote_agent, "annex", "pm", Ecto.UUID.generate(), :personal})

    start = fn -> Ontic.Workers.start_brief(caller, "Fix the retry.", repo: "octocat/api") end
    login = Ontic.HostCatalog.snapshot()

    Ontic.HostCatalog.put_for_test(%{readiness: %{harnesses: %{codex: %{ready: false}}}})
    assert {:error, "starter-mac has no Worker agent yet." <> _} = start.()
    assert Agents.list() == []

    Ontic.HostCatalog.put_for_test(login)
    assert {:ok, %{status: "queued", ticket: ref}} = start.()
    assert %{status: :queued} = Ontic.Workers.get(ref)
    assert %{harness: :codex, profile: "default"} = Agents.current_version(Agents.get("worker"))
    assert Agents.get("plain")
  end

  @tag spec: "ontic.attention.no_agent"
  test "the reason no agent can run names what to install or sign in to" do
    configure_starter!()
    codex = &%{codex: Map.merge(%{ready: false, modes: []}, &1)}
    why = &Ontic.HostCatalog.no_agent(Map.merge(Ontic.HostCatalog.snapshot(), &1))

    assert why.(%{checked_at: nil}) == nil
    now = DateTime.utc_now()

    assert why.(%{checked_at: now}).line ==
             "Install Claude Code, Codex, Antigravity or Grok on this machine and sign in."

    signed_out = codex.(%{installed: true, account: "Sign in required"})

    assert why.(%{checked_at: now, readiness: %{harnesses: signed_out}}).line ==
             "Sign in to Codex in a terminal on this machine."

    broken = codex.(%{installed: true, account: "Unknown"})

    assert why.(%{checked_at: now, readiness: %{harnesses: broken}}).line ==
             "Codex cannot start yet. Settings shows why under Harnesses and MCP."

    ready = codex.(%{installed: true, account: "Signed in", ready: true})
    assert why.(%{checked_at: now, readiness: %{harnesses: ready}}) == nil
  end

  @tag spec: "ontic.runtime.session.req.launch_executable"
  @tag spec: "ontic.runtime.session.req.standalone_threads"
  test "registry discovery without pins prefers a mapped personal account" do
    root = make_registry!(claude: ["default", "office"], codex: ["team"], grok: ["personal"])
    configure_starter!(profiles: [root: root], enabled_harnesses: [:claude, :codex, :grok])
    Ontology.Seeds.run!()
    Ontic.TestEnv.put(:service_path, root)
    Ontic.TestEnv.put(Ontic.Runtime.Launch, grok: Path.join(root, ".local/bin/grok"))
    Ontic.TestEnv.put(Ontic.Runtime.Executables, [])
    Ontic.TestEnv.put(Ontic.Ops.Health, [])
    for name <- ["claude", "codex", "grok"], do: File.ln_s!("/bin/sh", Path.join(root, name))
    assert {:ok, _} = Domains.ensure_profile_domain(:owner, {:codex, "team"}, :personal)
    Ontic.HostCatalog.put_for_test(Ontic.HostCatalog.discover(home: root))
    assert {:ok, thread} = Ontic.Threads.create_standalone(%{}, by: :owner)
    assert {thread.harness, thread.profile} == {:codex, "team"}
    assert Domains.mapped() == [{:codex, "team"}]
    assert {:ok, exe} = Ontic.Ops.Disk.realpath("/bin/sh")
    assert {:ok, ^exe} = Ontic.Runtime.Executables.resolve(:claude)
    assert Ontic.Runtime.Executables.catalog_installed?(:grok)
    assert {:ok, ^exe} = Ontic.Runtime.Executables.resolve(:grok)
  end
end
