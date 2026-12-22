defmodule Ontic.Ops.ReleaseHostTest do
  # Ontic.Release.migrate/0 against a scratch Postgres 17 cluster
  # (Ontic.ScratchPostgres). It runs in a VM of its own under mix run
  # --no-start, as bin/ontic eval runs it in the ship job: Ontic is not
  # started, and the migrations and seeds connect as ontic_owner.
  use ExUnit.Case, async: false

  alias Ontic.Ontology.Seeds
  alias Ontic.ScratchPostgres, as: PG

  @moduletag :host
  @moduletag timeout: 180_000

  @ontology_core 20_261_205_090_100
  @seeded ~w(instances profile_domains kinds link_kinds projects agents agent_versions)

  # Points Ontic.Repo and the config dir at the scratch cluster, then runs
  # what the ship job runs.
  @migrate """
  merge = fn key, overrides ->
    env = Keyword.merge(Application.fetch_env!(:ontic, key), overrides)
    Application.put_env(:ontic, key, env, persistent: true)
  end

  merge.(Ontic.Repo,
    pool: DBConnection.ConnectionPool,
    socket_dir: System.fetch_env!("SCRATCH_PG_SOCKET_DIR"),
    port: String.to_integer(System.fetch_env!("SCRATCH_PG_PORT")),
    database: "ontic_prod"
  )

  merge.(Ontic.Paths, config: System.fetch_env!("SCRATCH_CONFIG_DIR"))
  Ontic.Release.migrate()
  """

  setup do
    pg = PG.start!()
    on_exit(fn -> PG.stop(pg) end)
    {_, 0} = PG.db_setup(pg)
    %{pg: pg}
  end

  defp migrate!(pg) do
    {output, status} =
      System.cmd("mix", ["run", "--no-start", "--no-compile", "--no-deps-check", "-e", @migrate],
        env: [
          {"MIX_ENV", "test"},
          {"SCRATCH_PG_SOCKET_DIR", pg.base},
          {"SCRATCH_PG_PORT", Integer.to_string(pg.port)},
          {"SCRATCH_CONFIG_DIR", Path.dirname(PG.password_file(pg, "ontic_owner"))}
        ],
        stderr_to_stdout: true
      )

    assert status == 0, output
  end

  defp owner(pg, sql) do
    password = File.read!(PG.password_file(pg, "ontic_owner"))
    PG.psql(pg, ["-U", "ontic_owner", "-d", "ontic_prod", "-c", sql], [{"PGPASSWORD", password}])
  end

  defp counts(pg, tables) do
    {out, 0} =
      owner(pg, Enum.map_join(tables, " UNION ALL ", &"SELECT '#{&1}', count(*) FROM #{&1}"))

    for line <- String.split(out, "\n", trim: true), into: %{} do
      [table, n] = String.split(line, "|")
      {table, String.to_integer(n)}
    end
  end

  defp rollback_ontology_core!(pg) do
    {:ok, repo} =
      Ontic.Repo.start_link(
        name: nil,
        pool: DBConnection.ConnectionPool,
        pool_size: 2,
        socket_dir: pg.base,
        port: pg.port,
        database: "ontic_prod",
        username: "ontic_owner",
        password: File.read!(PG.password_file(pg, "ontic_owner"))
      )

    try do
      Ecto.Migrator.run(Ontic.Repo, :down, to: @ontology_core, dynamic_repo: repo, log: false)
    after
      GenServer.stop(repo)
    end
  end

  @tag spec: "ontic.deploy.req.migrate_before_flip"
  test "migrate seeds an empty ontic_prod, a second run writes nothing, and a rolled-back schema comes back seeded",
       %{pg: pg} do
    migrate!(pg)
    seeded = counts(pg, ["changes" | @seeded])

    assert seeded["instances"] == 1
    assert seeded["kinds"] == length(Seeds.kind_keys())
    assert seeded["link_kinds"] == length(Seeds.link_kind_keys())
    assert seeded["projects"] == 1
    assert seeded["agents"] == length(Ontic.Agents.Seeds.definitions(nil))
    assert seeded["changes"] > 0

    migrate!(pg)
    assert counts(pg, ["changes" | @seeded]) == seeded

    # The ontology migration rolls back: its foreign keys on projects drop
    # before the tables they point at.
    assert @ontology_core in rollback_ontology_core!(pg)
    assert {"\n", 0} = owner(pg, "SELECT to_regclass('projects')")

    migrate!(pg)
    assert counts(pg, @seeded) == Map.drop(seeded, ["changes"])
  end
end
