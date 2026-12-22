defmodule Ontic.Ontology.GrantsHostTest do
  # B1's audited tables on a real ontic_prod: bin/ontic-db-setup on a scratch
  # cluster, the migrations as ontic_owner, then what ontic_app may do.
  use ExUnit.Case, async: false

  alias Ontic.ScratchPostgres, as: PG

  @moduletag :host
  @moduletag timeout: 120_000

  @b1 ~w(facts fact_sources nodes sources kinds link_kinds conflicts projects profile_domains agents agent_versions pending_items holds)

  @tag spec: "ontic.ledger.app_role_cannot_erase"
  test "ontic_app holds no DELETE or TRUNCATE on any B1 table" do
    pg = PG.start!()
    on_exit(fn -> PG.stop(pg) end)
    {_, 0} = PG.db_setup(pg)
    password = &File.read!(PG.password_file(pg, &1))

    repo =
      start_supervised!(
        {Ontic.Repo,
         name: nil,
         pool: DBConnection.ConnectionPool,
         pool_size: 2,
         socket_dir: pg.base,
         port: pg.port,
         database: "ontic_prod",
         username: "ontic_owner",
         password: password.("ontic_owner")}
      )

    [_ | _] = Ecto.Migrator.run(Ontic.Repo, :up, all: true, dynamic_repo: repo, log: false)
    Ontic.Repo.put_dynamic_repo(repo)

    for table <- @b1, privilege <- ["DELETE", "TRUNCATE"] do
      %{rows: [[may?]]} =
        Ontic.Repo.query!("SELECT has_table_privilege('ontic_app', $1, $2)", [table, privilege])

      refute may?, "ontic_app may #{privilege} #{table}"
    end

    %{rows: [[insert?]]} =
      Ontic.Repo.query!("SELECT has_table_privilege('ontic_app', 'facts', 'INSERT')")

    assert insert?

    assert {out, 1} =
             PG.psql(pg, ["-U", "ontic_app", "-d", "ontic_prod", "-c", "TRUNCATE holds"], [
               {"PGPASSWORD", password.("ontic_app")}
             ])

    assert out =~ "permission denied for table holds"
  end
end
