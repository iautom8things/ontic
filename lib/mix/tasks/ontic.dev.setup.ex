defmodule Mix.Tasks.Ontic.Dev.Setup do
  use Mix.Task

  alias Ontic.{Bootstrap, Bw, Paths, Release, Repo}

  @shortdoc "Initialize the development instance and issue a one-time owner code"
  @impl Mix.Task
  def run([]) do
    unless Mix.env() == :dev, do: Mix.raise("Run mix setup in development")
    Mix.Task.run("app.config")
    Mix.Task.run("ecto.create")
    Bw.Distribution.build!(Application.fetch_env!(:ontic, Bw.Distribution)[:bundle_dir])

    dir = Paths.config_dir()
    lock = unwrap(Bootstrap.acquire_external_lock(dir))

    try do
      port = Application.fetch_env!(:ontic, OnticWeb.Endpoint)[:http][:port]
      agent = Application.fetch_env!(:ontic, OnticWeb.AgentEndpoint)[:http][:port]

      result =
        Bootstrap.preflight(
          config_dir: dir,
          lock_token: lock,
          db_self_id: self_id(),
          pg_port: String.to_integer(System.get_env("PGPORT", "5432")),
          browser_port: port,
          agent_port: agent
        )
        |> unwrap()

      Release.bootstrap_migrate_dev(dir)
      unless self_id() == result.id, do: Mix.raise("Instance identity mismatch")
      Bootstrap.mark_migrated!(dir, result.id, lock_token: lock)
      Release.bootstrap_claim(config_dir: dir, browser_port: port)
    after
      Bootstrap.release_external_lock(dir, lock)
    end
  end

  defp self_id do
    {:ok, id, _} =
      Ecto.Migrator.with_repo(Repo, fn repo ->
        if repo.query!("SELECT to_regclass('public.instances') IS NOT NULL").rows == [[true]] do
          case repo.query!("SELECT id::text FROM instances WHERE self").rows do
            [] -> nil
            [[id]] -> id
          end
        end
      end)

    id
  end

  defp unwrap({:ok, value}), do: value
  defp unwrap({:error, reason}), do: Mix.raise(Bootstrap.format_error(reason))
end
