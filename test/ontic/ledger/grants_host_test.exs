defmodule Ontic.Ledger.GrantsHostTest do
  # The grants on a real ontic_prod: bin/ontic-db-setup on a scratch cluster,
  # then the migrations as ontic_owner, as the release runs them.
  use ExUnit.Case, async: false

  alias Ontic.ScratchPostgres, as: PG

  @moduletag :host
  @moduletag timeout: 120_000

  @tag spec: "ontic.ledger.app_role_cannot_erase"
  test "after ontic_owner migrates ontic_prod, ontic_app cannot erase history" do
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

    may = fn table, privilege ->
      %{rows: [[may?]]} =
        Ontic.Repo.query!("SELECT has_table_privilege('ontic_app', $1, $2)", [table, privilege])

      {table, privilege, may?}
    end

    for table <- ["changes", "change_rows"],
        privilege <- ["UPDATE", "DELETE", "TRUNCATE"],
        do: assert(may.(table, privilege) == {table, privilege, false})

    for table <- Ontic.Ledger.audited_tables(),
        privilege <- ["DELETE", "TRUNCATE"],
        do: assert(may.(table, privilege) == {table, privilege, false})

    assert may.("look_tokens", "UPDATE") == {"look_tokens", "UPDATE", true}

    as_app = fn sql ->
      PG.psql(pg, ["-U", "ontic_app", "-d", "ontic_prod", "-c", sql], [
        {"PGPASSWORD", password.("ontic_app")}
      ])
    end

    assert {out, 1} = as_app.("TRUNCATE changes")
    assert out =~ "permission denied for table changes"
    assert {out, 1} = as_app.("DELETE FROM look_versions")
    assert out =~ "permission denied for table look_versions"
  end
end
