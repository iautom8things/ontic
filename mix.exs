defmodule Ontic.MixProject do
  use Mix.Project

  def project do
    [
      app: :ontic,
      # rel/env.sh.eex disables distribution for every release command.
      releases: [
        ontic: [
          cookie: "ontic_distribution_disabled",
          steps: [:assemble, &trim_os_mon/1, &stamp_otp/1, &Ontic.Bw.Distribution.package/1]
        ]
      ],
      version: System.get_env("ONTIC_VERSION", "0.2.0"),
      build_path: build_path(db()),
      elixir: "~> 1.19",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps(),
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      listeners: [Phoenix.CodeReloader],
      # Probe tests run only when a tier test names them; the default run skips them.
      test_ignore_filters: [&String.starts_with?(&1, "test/lint/probes/")]
    ]
  end

  @doc "The database this build is for, from ONTIC_DB. Postgres when it is unset."
  def db(name \\ System.get_env("ONTIC_DB")) do
    case name do
      name when name in [nil, "", "postgres"] -> :postgres
      "sqlite" -> :sqlite
      other -> Mix.raise("ONTIC_DB is postgres or sqlite, not #{inspect(other)}")
    end
  end

  @doc "The build folder of a database. The two never share compiled code."
  def build_path(:postgres), do: "_build"
  def build_path(:sqlite), do: "_build/sqlite"

  # Mix ships the ERTS version but omits the OTP patch level.
  defp stamp_otp(release) do
    source =
      Path.join([to_string(:code.root_dir()), "releases", System.otp_release(), "OTP_VERSION"])

    File.cp!(source, Path.join(release.version_path, "OTP_VERSION"))
    release
  end

  # Only macOS runs a helper of os_mon, and only cpu_sup.
  defp trim_os_mon(release) do
    keep = if :os.type() == {:unix, :darwin}, do: ["cpu_sup"], else: []

    for file <- Path.wildcard(Path.join(release.path, "lib/os_mon-*/priv/bin/*")),
        Path.basename(file) not in keep,
        do: File.rm!(file)

    release
  end

  # Configuration for the OTP application.
  #
  # Type `mix help compile.app` for more information.
  def application do
    [
      mod: {Ontic.Application, []},
      extra_applications: [:logger, :runtime_tools],
      # Carried and never started, so its memsup and disksup poll nothing.
      # Ontic.Ops.Capacity.CpuSup starts the one part it uses.
      included_applications: [:os_mon]
    ]
  end

  def cli do
    [
      preferred_envs: [precommit: :test, "test.run": :test]
    ]
  end

  defp migrate_sqlite(_args), do: apply(Ontic.Release, :migrate_sqlite, [Ontic.Repo])

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:test), do: ["lib", "test/support"]

  # A private checkout keeps its host's own files in ops/overlay, and the ship
  # step moves them into place in the source it extracts. An extracted source
  # that still has them would ship the public defaults. A checkout may build
  # with those, as the host tests and the release workflow do.
  defp elixirc_paths(:prod) do
    if File.dir?("ops/overlay") and not File.exists?(".git") do
      Mix.raise(
        "ops/overlay is not applied. Run bin/ontic-ship install-controller, then ship again."
      )
    end

    ["lib"]
  end

  defp elixirc_paths(_), do: ["lib"]

  # Specifies your project dependencies.
  #
  # Type `mix help deps` for examples and options.
  defp deps do
    [
      {:phoenix, "~> 1.8.4"},
      {:tz, "~> 0.28"},
      {:phoenix_ecto, "~> 4.5"},
      {:ecto_sql, "~> 3.13"},
      {:postgrex, ">= 0.0.0"},
      # A Postgres build has SQLite only in its tests, so no release carries it.
      {:ecto_sqlite3, "~> 0.26", if(db() == :sqlite, do: [], else: [only: :test])},
      {:phoenix_html, "~> 4.1"},
      {:phoenix_live_reload, "~> 1.2", only: :dev},
      {:phoenix_live_view, "~> 1.1.0"},
      {:lazy_html, ">= 0.1.0", only: :test},
      {:phoenix_live_dashboard, "~> 0.8.3"},
      {:esbuild, "~> 0.10", runtime: Mix.env() == :dev},
      {:tailwind, "~> 0.3", runtime: Mix.env() == :dev},
      {:heroicons,
       github: "tailwindlabs/heroicons",
       tag: "v2.2.0",
       sparse: "optimized",
       app: false,
       compile: false,
       depth: 1},
      {:swoosh, "~> 1.16"},
      {:req, "~> 0.5"},
      {:mint_web_socket, "~> 1.0"},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_poller, "~> 1.0"},
      {:gettext, "~> 1.0"},
      {:jason, "~> 1.2"},
      {:dns_cluster, "~> 0.2.0"},
      {:bandit, "~> 1.5"},
      {:bcrypt_elixir, "~> 3.3"},
      # Oban OSS from hexpm on the Basic engine; never the Pro repo.
      {:oban, "~> 2.20"},
      {:erlexec, "~> 2.2"},
      {:mdex, "~> 0.15"},
      {:ancora, "~> 1.3", only: [:dev, :test], runtime: false}
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  # For example, to install project dependencies and perform other setup tasks, run:
  #
  #     $ mix setup
  #
  # See the documentation for `Mix` for more info on aliases.
  defp aliases, do: aliases(db())

  # The test helper makes a SQLite build's database, and a release migrates one
  # the same way.
  defp aliases(:sqlite) do
    :postgres
    |> aliases()
    |> Keyword.delete(:test)
    |> Keyword.put(:"ecto.migrate", ["app.config", &migrate_sqlite/1])
  end

  defp aliases(:postgres) do
    [
      setup: ["deps.get", "assets.build", "ontic.dev.setup"],
      "ecto.setup": ["ecto.create", "ecto.migrate", "run priv/repo/seeds.exs"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"],
      "test.run": ["test"],
      # ontic.tailwind.fetch downloads Tailwind's binary. ontic.tailwind.sign
      # re-signs it on macOS, which otherwise kills it on launch. assets.build
      # and assets.deploy start here.
      "assets.setup": [
        "ontic.tailwind.fetch",
        "ontic.tailwind.sign",
        "esbuild.install --if-missing"
      ],
      "assets.build": ["compile", "assets.setup", "tailwind ontic", "esbuild ontic"],
      "assets.deploy": [
        "assets.setup",
        "tailwind ontic --minify",
        "esbuild ontic --minify",
        "phx.digest"
      ],
      # The CI gate. The test step excludes :host, :concurrency and :e2e
      # (test/test_helper.exs); make gates-host and make e2e run those.
      precommit: [
        "compile --warnings-as-errors",
        "deps.unlock --check-unused",
        "format --check-formatted",
        "ontic.lint.migrations",
        "ontic.lint.literals",
        "ontic.lint.tests",
        "spec.validate",
        "test"
      ]
    ]
  end
end
