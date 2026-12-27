defmodule Ontic.Release do
  @moduledoc """
  Tasks the release runs with `bin/ontic eval`, where Mix is not available.

  bin/ontic-ship's job runs `bin/ontic eval "Ontic.Release.migrate()"` with the
  new release while the old one keeps serving (ontic.deploy.req.migrate_before_flip).
  Migrations and the seeds run as ontic_owner, which owns ontic_prod's tables;
  the running release connects as ontic_app. The owner's password comes from
  ontic_owner.password in `Ontic.Paths.config_dir/0` at run time and never
  appears in an argv.

  A SQLite build has no owner role and reads no password. There `migrate/0` runs
  `priv/sqlite/migrations` and then makes the ledger's triggers again.
  """

  alias Ontic.Ledger.Triggers
  alias Ontic.Repo.ImportPostgres

  @app :ontic
  @db Application.compile_env(:ontic, :db, :postgres)

  @doc """
  Runs every pending migration, as ontic_owner on Postgres, then `Ontic.Ontology.Seeds.run!/0`,
  which writes only what is missing, so a fresh database or a new seed row
  needs no manual step. Raises, so the eval exits nonzero, when a migration or
  a seed fails.
  """
  @spec migrate() :: :ok
  def migrate do
    Application.load(@app)

    for repo <- Application.fetch_env!(@app, :ecto_repos) do
      connect_as_owner(repo)
      migrate_and_seed(repo)
    end

    :ok
  end

  if @db == :sqlite do
    defp connect_as_owner(_repo), do: :ok

    defp migrate_and_seed(repo) do
      migrate_sqlite(repo)
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, fn _repo -> Ontic.Ontology.Seeds.run!() end)
    end
  else
    defp connect_as_owner(repo, config_dir \\ Ontic.Paths.config_dir()) do
      config = Application.fetch_env!(@app, repo)
      Application.put_env(@app, repo, owner_config(config, config_dir))
    end

    defp migrate_and_seed(repo) do
      {:ok, _, _} =
        Ecto.Migrator.with_repo(repo, fn repo ->
          Ecto.Migrator.run(repo, :up, all: true)
          Ontic.Ontology.Seeds.run!()
        end)
    end
  end

  @doc """
  Runs a SQLite repo's pending migrations on a connection of their own, with no
  seeds. `mix ecto.migrate` runs this on a SQLite build. The repo must not be
  running.
  """
  @spec migrate_sqlite(Ecto.Repo.t()) :: :ok
  def migrate_sqlite(repo) do
    config = Application.fetch_env!(@app, repo)

    alone = [pool: DBConnection.ConnectionPool, foreign_keys: :off]
    Application.put_env(@app, repo, Keyword.merge(config, alone))

    try do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &upgrade_sqlite/1, pool_size: 1)
      # No password guards the file. SQLite gives the ones beside it the same mode.
      File.chmod!(config[:database], 0o600)
      :ok
    after
      Application.put_env(@app, repo, config)
    end
  end

  @doc """
  The migrations, the foreign key check, the triggers and the planner's counts of
  a SQLite repo that is running with `foreign_keys: :off`. With them on, a migration that builds a
  table again would delete the rows that point at the old one. `:paths` names
  other migration folders than the repo's own.
  """
  @spec upgrade_sqlite(Ecto.Repo.t(), keyword()) :: :ok
  def upgrade_sqlite(repo, opts \\ []) do
    Triggers.foreign_keys_off?(repo) ||
      raise("SQLite migrations need a connection with foreign keys off")

    repo.query!("PRAGMA recursive_triggers = on")
    {paths, opts} = Keyword.pop_lazy(opts, :paths, fn -> Ecto.Migrator.migrations_path(repo) end)
    Ecto.Migrator.run(repo, paths, :up, [all: true] ++ opts)

    case repo.query!("SELECT DISTINCT \"table\", parent FROM pragma_foreign_key_check").rows do
      [] ->
        :ok

      broken ->
        raise "rows point at missing ones: #{Enum.map_join(broken, ", ", &Enum.join(&1, " to "))}"
    end

    Triggers.refresh!(repo)
    {:ok, _} = Ontic.Repo.Pool.count_for_planner(repo)
    :ok
  end

  @doc """
  Copies the Postgres database that the Postgrex options `source` name into this
  build's SQLite file, which must not exist yet (`Ontic.Repo.ImportPostgres`),
  and prints the rows of each table. Run it by hand on a SQLite build with Ontic
  stopped, then `migrate/0`:

      bin/ontic eval 'Ontic.Release.import_postgres(
        [hostname: "localhost", port: 5433, database: "copy", username: "reader"], check: true)'

  With `check: true` it does everything and keeps no file, so it names every row
  SQLite would refuse. Read a password from a file in the call, not from an argv.
  """
  @spec import_postgres(keyword(), check: boolean()) :: :ok
  def import_postgres(source, opts \\ []) do
    @db == :sqlite || raise "only a SQLite build imports a Postgres database"
    Application.load(@app)
    Logger.configure(level: :warning)

    [repo | _] = Application.fetch_env!(@app, :ecto_repos)
    target = Application.fetch_env!(@app, repo)[:database]
    {time, counts} = :timer.tc(fn -> ImportPostgres.run!(repo, source, target, opts) end)

    for {table, count} <- Enum.sort(counts), do: IO.puts("#{table} #{count}")
    result = if opts[:check], do: "would go into", else: "are in"
    rows = counts |> Map.values() |> Enum.sum()

    IO.puts(
      "#{rows} rows of #{map_size(counts)} tables #{result} #{target}, #{div(time, 1000)} ms"
    )
  end

  @doc """
  Runs migrations and phase-1 seeds in a dev/Mix checkout without starting
  Phoenix or background workers, loading the starter `instance` config from
  `config_dir`.
  """
  @spec bootstrap_migrate_dev(Path.t()) :: :ok
  def bootstrap_migrate_dev(config_dir) when is_binary(config_dir) do
    Application.load(@app)

    instance_path = Path.join(config_dir, "instance")
    alias_path = Ontic.Paths.fleet_host_alias()
    {:ok, cfg} = Ontic.Instances.Config.read(instance_path, alias_path)
    Application.put_env(@app, Ontic.Instances.Config, Map.to_list(cfg))

    Enum.each(Application.fetch_env!(@app, :ecto_repos), &migrate_and_seed/1)
  end

  @doc """
  Issues a single-use 10-minute setup claim code when no owner exists and prints
  it directly to local stdout (never logs, files, URLs, or agent tools).
  """
  @spec bootstrap_claim(keyword()) :: :ok
  def bootstrap_claim(opts \\ []) do
    Application.load(@app)

    [repo | _] = Application.fetch_env!(@app, :ecto_repos)
    connect_as_owner_if_present(repo, opts)

    {:ok, _, _} =
      Ecto.Migrator.with_repo(repo, fn _repo ->
        print_claim_code(opts)
      end)

    :ok
  end

  @doc """
  Prints what an agent gets from memory the old way and the new way, for a project
  (nil for a chat without one) and one question or a list of them
  (`Ontic.Memory.Compare`):

      bin/ontic eval 'Ontic.Release.compare_memory("my-app", ["Which database do we use?"])'

  It opens the store by itself, may run beside Ontic, and the database refuses any
  write it would make.
  """
  @spec compare_memory(String.t() | nil, String.t() | [String.t()]) :: :ok
  def compare_memory(project, questions) do
    Application.load(@app)
    repo = Ontic.Repo
    connect_as_owner_if_present(repo, [])

    {:ok, _, _} =
      Ecto.Migrator.with_repo(repo, fn _repo -> print_comparison(project, questions) end,
        pool_size: 1
      )

    :ok
  end

  @doc false
  def print_comparison(project, questions) do
    {:ok, :ok} =
      Ontic.Repo.transaction(fn ->
        read_only(fn ->
          for question <- List.wrap(questions) do
            case Ontic.Memory.Compare.print(project, question) do
              :ok -> IO.puts("")
              {:error, :unknown_project} -> raise "No project #{project} here."
            end
          end
        end)

        :ok
      end)

    :ok
  end

  if @db == :sqlite do
    defp read_only(fun) do
      Ontic.Repo.query!("PRAGMA query_only = ON")
      fun.()
    after
      Ontic.Repo.query!("PRAGMA query_only = OFF")
    end
  else
    defp read_only(fun) do
      Ontic.Repo.query!("SET TRANSACTION READ ONLY")
      fun.()
    end
  end

  @doc """
  Issues and prints a setup claim code against an already-started Repo (for
  Mix checkout runs and tests). Never logs the code.
  """
  @spec print_claim_code(keyword()) :: :ok
  def print_claim_code(opts \\ []) do
    browser_port = Keyword.get(opts, :browser_port, Ontic.Instances.Config.get(:browser_port))
    io = Keyword.get(opts, :io, &IO.puts/1)

    case Ontic.Accounts.issue_setup_claim(opts) do
      {:ok, %{code: code, expires_at: expires_at}} ->
        stamp = Calendar.strftime(expires_at, "%H:%M UTC")

        io.(
          """
          Ontic setup code (single use, expires at #{stamp}):
            #{code}

          Open http://127.0.0.1:#{browser_port}/setup on this machine to claim ownership.
          """
          |> String.trim_trailing()
        )

        :ok

      {:error, :owner_exists} ->
        io.("Ontic already has an owner. Sign in at http://127.0.0.1:#{browser_port}/login.")
        :ok
    end
  end

  if @db == :sqlite do
    defp connect_as_owner_if_present(_repo, _opts), do: :ok
  else
    defp connect_as_owner_if_present(repo, opts) do
      dir = Keyword.get(opts, :config_dir, Ontic.Paths.config_dir())
      if File.regular?(Path.join(dir, "ontic_owner.password")), do: connect_as_owner(repo, dir)
    end
  end

  @doc """
  A repo config that connects as ontic_owner with the password from
  ontic_owner.password in `config_dir`. A missing file raises with its path,
  never a password.
  """
  @spec owner_config(keyword(), Path.t()) :: keyword()
  def owner_config(config, config_dir \\ Ontic.Paths.config_dir()) do
    password = config_dir |> Path.join("ontic_owner.password") |> File.read!() |> String.trim()
    Keyword.merge(config, username: "ontic_owner", password: password)
  end

  @doc """
  Writes a checked copy of a SQLite build's database to `path`, whether Ontic
  runs or not. Raises when it cannot.
  """
  @spec snapshot(Path.t()) :: :ok
  def snapshot(path) do
    with {:error, reason} <- Ontic.Repo.Snapshot.take(sqlite_file!(), path), do: raise(reason)
  end

  @doc """
  Puts a snapshot in place of a SQLite build's database. Stop Ontic first: it
  refuses a database that is in use. It prints where the old one is kept. Run
  `migrate/0` next, since a snapshot can be older than this release.
  """
  @spec restore(Path.t()) :: :ok
  def restore(path) do
    case Ontic.Repo.Snapshot.restore(path, sqlite_file!()) do
      {:ok, nil} -> IO.puts("Restored #{path}. There was no database before.")
      {:ok, kept} -> IO.puts("Restored #{path}. The old database is #{kept}.")
      {:error, reason} -> raise reason
    end
  end

  defp sqlite_file! do
    Application.load(@app)

    Application.fetch_env!(@app, :db) == :sqlite ||
      raise "This release runs on Postgres. Use pg_dump and pg_restore."

    Application.fetch_env!(@app, Ontic.Repo)[:database]
  end
end
