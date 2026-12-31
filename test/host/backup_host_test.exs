defmodule Ontic.Host.BackupHostTest do
  # Real pg_dump -Fc dumps of a scratch ontic_prod (Ontic.ScratchPostgres, set
  # up by bin/ontic-db-setup), read back with pg_restore --list: the nightly
  # job's and the one bin/ontic-ship takes before it submits the job.
  use ExUnit.Case, async: false

  alias Ontic.ScratchPostgres, as: PG

  @moduletag :host
  @moduletag timeout: 180_000

  setup_all do
    pg = PG.start!()
    on_exit(fn -> PG.stop(pg) end)
    {_, 0} = PG.db_setup(pg)

    {_, 0} =
      PG.psql(
        pg,
        [
          "-U",
          "ontic_owner",
          "-d",
          "ontic_prod",
          "-c",
          "CREATE TABLE backup_probe (id int PRIMARY KEY, note text); INSERT INTO backup_probe VALUES (1, 'kept')"
        ],
        [{"PGPASSWORD", File.read!(PG.password_file(pg, "ontic_owner"))}]
      )

    %{pg: pg}
  end

  defp restore_list(dump) do
    {list, 0} = System.cmd("pg_restore", ["--list", dump], stderr_to_stdout: true)
    list
  end

  @tag spec: "ontic.deploy.req.nightly_backup"
  test "the nightly job dumps ontic_prod as ontic_owner, and pg_restore reads it", %{pg: pg} do
    dir = Ontic.TestTmp.dir!("nightly-host")
    previous = Application.get_env(:ontic, Ontic.Jobs.Backup)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ontic, Ontic.Jobs.Backup, previous),
        else: Application.delete_env(:ontic, Ontic.Jobs.Backup)
    end)

    Application.put_env(:ontic, Ontic.Jobs.Backup,
      dir: dir,
      host: "127.0.0.1",
      port: pg.port,
      password_file: PG.password_file(pg, "ontic_owner")
    )

    assert :ok = Ontic.Jobs.Backup.perform(%Oban.Job{args: %{"date" => "2026-12-15"}})

    dump = Path.join(dir, "nightly-2026-12-15.dump")
    assert restore_list(dump) =~ "TABLE public backup_probe"
    assert Ontic.Jobs.Backup.check(dump) == :ok
  end

  @tag spec: "ontic.deploy.req.backup_before_handoff"
  test "bin/ontic-ship's pre-ship dump reads back with pg_restore", %{pg: pg} do
    backups = Path.join(pg.home, ".local/state/ontic/backups")
    File.mkdir_p!(backups)

    {output, status} =
      System.cmd(
        "bash",
        ["-c", ~s(. "$1" && ID=8b41d2f && backup_db), "ship", Path.expand("bin/ontic-ship")],
        env: [
          {"HOME", pg.home},
          {"PGHOST", "127.0.0.1"},
          {"PGPORT", Integer.to_string(pg.port)},
          {"PGPASSWORD", nil},
          {"PGUSER", nil}
        ],
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert output =~ "backed up ontic_prod to #{backups}/pre-8b41d2f.dump"
    refute output =~ File.read!(PG.password_file(pg, "ontic_owner"))
    assert restore_list(Path.join(backups, "pre-8b41d2f.dump")) =~ "TABLE public backup_probe"
  end
end
