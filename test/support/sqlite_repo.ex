defmodule Ontic.SqliteRepo do
  @moduledoc """
  A repo on `Ontic.Repo.Pool` with a SQLite file of its own, for tests that run
  beside Postgres. Each test module defines one, so async modules never share:

      defmodule Repo, do: use(Ontic.SqliteRepo)
      setup do: Ontic.SqliteRepo.start!(Repo, ["CREATE TABLE t (id INTEGER)"])
  """

  defmacro __using__(_opts) do
    quote do
      use Ecto.Repo, otp_app: :ontic, adapter: Ecto.Adapters.SQLite3
      defdelegate default_options(operation), to: Ontic.Repo.Pool
    end
  end

  @doc "Starts `repo` on a new file under the test's supervisor, runs `statements` and gives the path."
  def start!(repo, statements \\ []) do
    path = Path.join(Ontic.TestTmp.dir!("sqlite"), "test.db")

    ExUnit.Callbacks.start_supervised!(
      {repo, database: path, pool: Ontic.Repo.Pool, pool_size: 5, busy_timeout: 5_000, log: false}
    )

    for sql <- statements, do: repo.query!(sql, [], write: true)
    path
  end
end
