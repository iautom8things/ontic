defmodule Ontic.Ops.StarterRuntimeConfigTest do
  # Verifies config/runtime.exs in :prod for a starter instance: empty hidden
  # skills, zero hardcoded employer repo roots/owners, zero private boards,
  # zero dotfiles agent shims, and no external mcpd URL.
  # async: false -- moves OS HOME to read config/runtime.exs in :prod
  use ExUnit.Case, async: false

  @moduletag :ops

  @starter_id "0193a000-0000-7000-8000-000000000303"

  defp read_prod_runtime(home, opts \\ []) do
    Ontic.InstanceFixture.runtime(home, %{
      "ONTIC_REPOS_ROOTS" => opts[:repos_roots],
      "ONTIC_LOCAL_DATABASE" => opts[:local_database],
      "PGHOST" => opts[:pghost]
    })[:ontic]
  end

  # A SQLite build has one file in the state folder, whatever the Postgres name.
  if Application.compile_env(:ontic, :db, :postgres) == :sqlite do
    defp database(home, _name), do: Path.join(home, ".local/state/ontic/ontic.db")
    defp connections, do: 4
  else
    defp database(_home, name), do: name
    defp connections, do: 20
  end

  defp write_starter_home!(dir) do
    config_dir = Path.join(dir, ".config/ontic")
    File.mkdir_p!(config_dir)

    Ontic.InstanceFixture.write!(dir, %{
      "id" => @starter_id,
      "domains" => ["personal"],
      "seed_set" => "starter",
      "enabled_harnesses" => ["claude"],
      "tailnet_opt_in" => false
    })

    File.write!(Path.join(config_dir, "ontic_app.password"), "starter-app-pw\n")
    File.write!(Path.join(config_dir, "secret_key_base"), String.duplicate("a", 64) <> "\n")
    dir
  end

  if Application.compile_env(:ontic, :db, :postgres) == :sqlite do
    @tag spec: "ontic.platform.starter_sqlite"
    test "a launcher that knows only Postgres cannot start a SQLite release" do
      home = Ontic.TestTmp.dir!("starter-runtime") |> write_starter_home!()

      assert_raise RuntimeError, ~r/Install the newest Ontic/, fn ->
        read_prod_runtime(home, local_database: "ontic_local", pghost: "/tmp/ontic-socket")
      end
    end
  end

  @tag spec: "ontic.platform.host_file"
  test "a home host starts on its host.json, and still starts once that file breaks" do
    home = Ontic.TestTmp.dir!("host-file-runtime") |> write_starter_home!()
    Ontic.InstanceFixture.write!(home, %{"seed_set" => "home", "enabled_harnesses" => ["claude"]})
    file = Path.join(home, ".config/ontic/host.json")

    File.write!(
      file,
      Jason.encode!(%{
        github_account: "robin",
        diagnose: "src/app",
        shim_dir: "shims",
        boards: [%{path: "boards/app", domain: "work"}],
        repos: %{roots: ["src"], domain_rules: []}
      })
    )

    Ontic.TestEnv.put(:host_defaults, Ontic.Compat.HostDefaults)

    ontic = read_prod_runtime(home)
    assert ontic[:host_file].diagnose == "src/app"
    assert ontic[:host_file_problem] == nil
    assert ontic[:github_accounts] == %{personal: "robin", work: "robin"}
    assert ontic[Ontic.Diagnose][:repo] == Path.join(home, "src/app")

    assert ontic[Ontic.Ops.Health][:shims] ==
             Enum.map(~w(claude codex agy), &Path.join(home, "shims/#{&1}"))

    assert ontic[Ontic.Bw][:boards] == [{Path.join(home, "boards/app"), :work}]
    assert ontic[Ontic.Repos][:roots] == [Path.join(home, "src")]

    File.write!(file, "{")
    broken = read_prod_runtime(home)
    assert broken[:host_file] == ontic[:host_file]
    assert broken[Ontic.Bw] == ontic[Ontic.Bw]

    assert broken[:host_file_problem] =~
             "host.json is not valid JSON. Ontic runs on the last copy"
  end

  @tag spec: "ontic.platform.host_file"
  test "a starter takes its repo folders and work rules from its host.json" do
    home = Ontic.TestTmp.dir!("starter-host-file") |> write_starter_home!()

    File.write!(
      Path.join(home, ".config/ontic/host.json"),
      Jason.encode!(%{
        repos: %{
          roots: ["src", "/data/src"],
          domain_rules: [%{path: "/data/src/birch", domain: "work"}]
        },
        work_owners: ["northwind"]
      })
    )

    Ontic.TestEnv.put(:host_defaults, Ontic.Compat.HostDefaults)
    repos = read_prod_runtime(home)[Ontic.Repos]

    assert repos == [
             roots: [Path.join(home, "src"), "/data/src"],
             domain_rules: [{"/data/src/birch", :work}],
             work_owners: ["northwind"]
           ]

    Ontic.TestEnv.put(Ontic.Repos, repos)

    for {path, owner, domain} <- [
          {"/data/src/birch", nil, :work},
          {"/data/src/birch/api", "northwind", :work},
          {"/data/src/birch/toy", "robin", :personal},
          {"/data/src/toy", "northwind", :personal}
        ] do
      assert {^domain, _why} = Ontic.Repos.Domain.classify(path, owner, [])
    end

    named = read_prod_runtime(home, repos_roots: "/tmp/projects")[Ontic.Repos]
    assert named == Keyword.replace!(repos, :roots, ["/tmp/projects"])
  end

  @tag spec: "ontic.platform.host_file"
  test "an install takes every ticket board of its host.json in the domain written there" do
    home = Ontic.TestTmp.dir!("starter-boards") |> write_starter_home!()
    Ontic.TestEnv.put(:host_defaults, Ontic.Compat.HostDefaults)

    File.write!(
      Path.join(home, ".config/ontic/host.json"),
      Jason.encode!(%{
        boards: [%{path: "/data/boards/oak", domain: "work"}, %{path: "elm", domain: "personal"}]
      })
    )

    boards = fn env -> Ontic.InstanceFixture.runtime(home, env)[:ontic][Ontic.Bw][:boards] end
    elm = {Path.join(home, "elm"), :personal}
    oak = {"/data/boards/oak", :work}

    # The instance file says personal only.
    assert boards.(%{}) == [oak, elm]

    assert boards.(%{"ONTIC_BW_BOARDS" => "/src/one:#{home}/elm"}) ==
             [{"/src/one", :personal}, elm, oak]

    Ontic.InstanceFixture.write!(home, %{"domains" => ["personal"], "seed_set" => "home"})
    assert boards.(%{}) == [oak, elm]
  end

  @tag spec: "ontic.platform.instance_config"
  @tag spec: "ontic.ontology.req.starter_vocabulary_phase"
  test "starter runtime keeps private config empty, gates launcher setup on local DB, and preserves home config" do
    home = Ontic.TestTmp.dir!("starter-runtime") |> write_starter_home!()
    ontic = read_prod_runtime(home)

    refute Keyword.has_key?(ontic, :setup_mode)
    assert ontic[Ontic.Repo][:database] == database(home, "ontic_prod")
    assert ontic[Ontic.Repo][:pool_size] == connections()
    assert ontic[Ontic.Jobs.Backup][:database] == "ontic_prod"
    assert ontic[Ontic.Instances.Config][:seed_set] == :starter
    assert ontic[Ontic.Instances.Config][:domains] == [:personal]
    assert ontic[:hidden_skills] == []
    assert ontic[:github_accounts] == %{}
    assert ontic[Ontic.Repos] == [roots: [], domain_rules: [], work_owners: []]
    assert ontic[Ontic.Bw] == [boards: []]
    refute ontic[Ontic.Runtime.Profiles][:root]
    refute ontic[Ontic.Runtime.Launch][:shim_dir]
    assert ontic[Ontic.Ops.Health][:shims] == []
    refute Keyword.has_key?(ontic[Ontic.Ops.Health], :mcpd_url)
    refute Keyword.has_key?(ontic, Ontic.Diagnose)

    launcher =
      read_prod_runtime(home,
        local_database: "ontic_local",
        repos_roots: "/tmp/projects:/tmp/work"
      )

    assert launcher[:setup_mode] == :launcher
    assert launcher[Ontic.Repo][:database] == database(home, "ontic_local")
    assert launcher[Ontic.Jobs.Backup][:database] == "ontic_local"

    assert launcher[Ontic.Repos] == [
             roots: ["/tmp/projects", "/tmp/work"],
             domain_rules: [],
             work_owners: []
           ]

    Ontic.InstanceFixture.write!(home, %{
      "id" => @starter_id,
      "domains" => ["work", "personal"],
      "seed_set" => "home",
      "enabled_harnesses" => ["claude", "codex"],
      "tailnet_opt_in" => false
    })

    legacy = read_prod_runtime(home, local_database: "ontic_local")
    refute Keyword.has_key?(legacy, :setup_mode)
    assert legacy[Ontic.Repo][:database] == database(home, "ontic_prod")
    assert length(legacy[Ontic.Bw][:boards]) == 3
    assert legacy[Ontic.Ops.Health][:mcpd_url] == "http://127.0.0.1:7425/healthz"
    assert legacy[Ontic.Diagnose][:repo] == Path.join(home, "src/ontic")
  end

  @tag spec: "ontic.deploy.req.local_install"
  @tag spec: "ontic.deploy.req.healthz_fields"
  @tag spec: "ontic.domains.req.starter_no_private_profiles"
  @tag spec: "ontic.runtime.session.req.launch_executable"
  test "starter reads personal registry, boards, explicit pins, and healthz shim probes" do
    home = Ontic.TestTmp.dir!("starter-profiles") |> write_starter_home!()

    Ontic.InstanceFixture.write!(home, %{
      "id" => @starter_id,
      "domains" => ["personal"],
      "seed_set" => "starter",
      "enabled_harnesses" => ["claude", "codex", "antigravity"],
      "tailnet_opt_in" => false
    })

    root = Path.join(home, "my profiles")
    dir = Path.join(root, "claude-profiles")
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "config.json"),
      Jason.encode!(%{profiles: %{private: %{config_dir: home}}})
    )

    env = %{
      "ONTIC_PROFILES_ROOT" => root,
      "ONTIC_CLAUDE_BIN" => "",
      "ONTIC_CODEX_BIN" => "/bin/sh",
      "ONTIC_ANTIGRAVITY_BIN" => "/bin/sh",
      "ONTIC_SHIM_DIR" => "/opt/my shims",
      "ONTIC_BW_BOARDS" => "/src/one:/src/two words:/src/one"
    }

    config = Ontic.InstanceFixture.runtime(home, env)[:ontic]
    assert config[Ontic.Bw][:boards] == [{"/src/one", :personal}, {"/src/two words", :personal}]
    assert config[Ontic.Ops.Health][:shims] == ["/opt/my shims/claude"]

    for key <- [
          Ontic.Instances.Config,
          Ontic.Runtime.Profiles,
          Ontic.Runtime.Launch,
          Ontic.Runtime.Executables,
          Ontic.Ops.Health
        ] do
      Ontic.TestEnv.put(key, config[key])
    end

    refute Ontic.Runtime.Profiles.native?()
    assert {:ok, %{home: ^home}} = Ontic.Runtime.Profiles.Registry.fetch(:claude, "private")
    assert {:ok, "/opt/my shims/claude"} = Ontic.Runtime.Executables.resolve(:claude)
    assert Ontic.Runtime.Profiles.list(:antigravity) == ["default"]
    assert Ontic.Runtime.Profiles.installed?(:antigravity, "default")

    assert {:ok, expected} = Ontic.Ops.Disk.realpath("/bin/sh")
    assert {:ok, ^expected} = Ontic.Runtime.Executables.resolve(:antigravity)
    Ontic.TestEnv.put(Ontic.Runtime.Executables, antigravity: Path.join(home, "missing"))
    assert Ontic.Runtime.Profiles.list(:antigravity) == []
  end

  @tag spec: "ontic.platform.trusted_proxy"
  test "release boot reads proxy and journal settings and uses the Linux XDG instance" do
    home = Ontic.TestTmp.dir!("proxy-runtime") |> write_starter_home!()
    dir = Path.join([home, ".config", "ontic"])
    File.write!(Path.join(dir, "proxy_token"), String.duplicate("t", 32))
    custom = Path.join(home, "config with spaces")

    if :os.type() == {:unix, :linux} do
      File.mkdir!(custom)
      File.rename!(dir, Path.join(custom, "ontic"))
    end

    env = %{
      "HOME" => home,
      "ONTIC_ACCESS_MODE" => "trusted_proxy",
      "ONTIC_LOCAL_DATABASE" => "ontic_local",
      "ONTIC_PROXY_ORIGINS" => "https://phone.example",
      "ONTIC_LOG_FORMAT" => "journal",
      "XDG_CONFIG_HOME" => custom
    }

    config = Ontic.InstanceFixture.runtime(home, env)
    assert config[:ontic][Ontic.Repo][:database] == database(home, "ontic_local")
    assert config[:ontic][Ontic.Jobs.Backup][:database] == "ontic_local"
    assert config[:logger][:default_formatter][:colors] == [enabled: false]

    assert config[:ontic][OnticWeb.Plugs.TailnetUser][:trusted_proxy].origins == [
             "https://phone.example"
           ]

    assert "https://phone.example" in config[:ontic][OnticWeb.Endpoint][:check_origin]

    if :os.type() == {:unix, :linux} do
      assert config[:ontic][Ontic.Paths][:config] == Path.join(custom, "ontic")
      assert config[:ontic][:service_path] =~ Path.join(home, ".local/bin")
    end
  end
end
