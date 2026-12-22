defmodule Ontic.Release do
  @moduledoc """
  Tasks the release runs with `bin/ontic eval`, where Mix is not available.

  bin/ontic-ship's job runs `bin/ontic eval "Ontic.Release.migrate()"` with the
  new release while the old one keeps serving (ontic.deploy.req.migrate_before_flip).
  Migrations and the seeds run as ontic_owner, which owns ontic_prod's tables;
  the running release connects as ontic_app. The owner's password comes from
  ontic_owner.password in `Ontic.Paths.config_dir/0` at run time and never
  appears in an argv.
  """

  @app :ontic

  @doc """
  Runs every pending migration as ontic_owner, then `Ontic.Ontology.Seeds.run!/0`,
  which writes only what is missing, so a fresh database or a new seed row
  needs no manual step. Raises, so the eval exits nonzero, when a migration or
  a seed fails.
  """
  @spec migrate() :: :ok
  def migrate do
    Application.load(@app)

    for repo <- Application.fetch_env!(@app, :ecto_repos) do
      Application.put_env(@app, repo, owner_config(Application.fetch_env!(@app, repo)))

      {:ok, _, _} =
        Ecto.Migrator.with_repo(repo, fn repo ->
          Ecto.Migrator.run(repo, :up, all: true)
          Ontic.Ontology.Seeds.run!()
        end)
    end

    :ok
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

    for repo <- Application.fetch_env!(@app, :ecto_repos) do
      {:ok, _, _} =
        Ecto.Migrator.with_repo(repo, fn repo ->
          Ecto.Migrator.run(repo, :up, all: true)
          Ontic.Ontology.Seeds.run!()
        end)
    end

    :ok
  end

  @doc """
  Issues a single-use 10-minute setup claim code when no owner exists and prints
  it directly to local stdout (never logs, files, URLs, or agent tools).
  """
  @spec bootstrap_claim(keyword()) :: :ok
  def bootstrap_claim(opts \\ []) do
    Application.load(@app)

    [repo | _] = Application.fetch_env!(@app, :ecto_repos)
    config = Application.fetch_env!(@app, repo)

    if config_owner_password_present?(opts) do
      Application.put_env(
        @app,
        repo,
        owner_config(config, Keyword.get(opts, :config_dir, Ontic.Paths.config_dir()))
      )
    end

    {:ok, _, _} =
      Ecto.Migrator.with_repo(repo, fn _repo ->
        print_claim_code(opts)
      end)

    :ok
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

  defp config_owner_password_present?(opts) do
    dir = Keyword.get(opts, :config_dir, Ontic.Paths.config_dir())
    File.regular?(Path.join(dir, "ontic_owner.password"))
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
end
