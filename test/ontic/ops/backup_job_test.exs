defmodule Ontic.Ops.BackupJobTest do
  # Ontic.Jobs.Backup with a pg_dump stand-in in a tmp dir, and the cron entry
  # config/runtime.exs gives it. The job reads its options from the app env, so
  # the module runs alone.
  # async: false -- mutates OS HOME and traces global Cmd.run_leaf calls
  use Ontic.DataCase, async: false

  @moduletag :ops
  use Oban.Testing, repo: Ontic.Repo

  import ExUnit.CaptureLog
  import Ontic.DataCase, only: [only: 1]
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.Jobs.Backup
  alias Ontic.Ops.Cmd
  alias Ontic.Ops.LocalZone

  setup do
    dir = Ontic.TestTmp.dir!("backup")
    backups = Path.join(dir, "backups")
    File.mkdir_p!(backups)

    for day <- 1..14 do
      File.write!(Path.join(backups, "nightly-2026-12-#{pad(day)}.dump"), "PGDMP old")
    end

    File.write!(Path.join(backups, "pre-8b41d2f.dump"), "PGDMP pre-ship")

    {:ok, dir: dir, backups: backups}
  end

  defp pad(day), do: String.pad_leading("#{day}", 2, "0")

  # Logs its argv and which password variables it saw, then writes -f.
  defp pg_dump(dir, status) do
    path = Path.join(dir, "pg_dump")
    log = Path.join(dir, "pg_dump.log")

    File.write!(path, """
    #!/bin/sh
    printf 'argv: %s\\n' "$*" >> #{log}
    [ -z "$PGPASSWORD" ] || echo "PGPASSWORD set" >> #{log}
    echo "server user: $PGREQUIREPEER, wait: $PGCONNECT_TIMEOUT" >> #{log}
    if [ -n "$PGPASSFILE" ]; then
      echo "PGPASSFILE set" >> #{log}
      case "$PGPASSFILE" in
        #{dir}/runtime/.pgpass-*/pgpass)
          ls -ld "$(dirname "$PGPASSFILE")" | grep -q '^drwx------' && echo private >> #{log} ;;
      esac
    fi
    if [ -n "$PGPASSFILE" ] && grep -Fxq '*:*:*:*:CANARY-PG-OWNER\\\\host\\:port' "$PGPASSFILE"; then
      echo "password escaped" >> #{log}
    fi
    [ #{status} = 0 ] || { echo "pg_dump: error: connection failed" >&2; exit #{status}; }
    while [ $# -gt 0 ]; do [ "$1" = -f ] && out="$2"; shift; done
    printf 'PGDMP' > "$out"
    """)

    File.chmod!(path, 0o755)
    {path, log}
  end

  defp nightly(backups),
    do: backups |> File.ls!() |> Enum.filter(&String.starts_with?(&1, "nightly-")) |> Enum.sort()

  @tag skip: only(:postgres)
  @tag spec: "ontic.deploy.req.nightly_backup"
  @tag spec: "ontic.deploy.req.no_secrets_in_output"
  test "nightly dump rotates to 14, keeps the newest pre-ship dumps, passes password via private PGPASSFILE, and bounds timeout",
       %{dir: dir, backups: backups} do
    # Of the dumps before a ship, one goes that is over 14 days old and not among the newest 2.
    for {sha, days} <- [{"1111111", 20}, {"2222222", 30}] do
      path = Path.join(backups, "pre-#{sha}.dump")
      File.write!(path, "PGDMP pre-ship")
      File.touch!(path, System.os_time(:second) - days * 86_400)
    end

    {pg_dump, log} = pg_dump(dir, 0)
    password_file = Path.join(dir, "ontic_owner.password")
    File.write!(password_file, "CANARY-PG-OWNER\\host:port\n")

    Ontic.TestEnv.put(Backup,
      pg_dump: pg_dump,
      dir: backups,
      runtime_dir: Path.join(dir, "runtime"),
      password_file: password_file,
      port: 6543,
      require_peer: "robin",
      connect_timeout: "5"
    )

    supervisor = start_supervised!(Task.Supervisor)

    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        receive do
          :run -> perform_job(Backup, %{"date" => "2026-12-15"})
        end
      end)

    mfa = {Cmd, :run_leaf, 3}
    Code.ensure_loaded!(Cmd)
    :erlang.trace_pattern(mfa, true, [:local])
    :erlang.trace(task.pid, true, [:call])
    on_exit(fn -> :erlang.trace_pattern(mfa, false, [:local]) end)

    send(task.pid, :run)
    assert :ok = Task.await(task)
    assert_receive {:trace, _, :call, {Cmd, :run_leaf, [_, _, opts]}}
    assert opts[:timeout] == to_timeout(minute: 20)

    assert File.read!(Path.join(backups, "nightly-2026-12-15.dump")) == "PGDMP"
    new = File.stat!(Path.join(backups, "nightly-2026-12-15.dump"))
    assert Bitwise.band(new.mode, 0o777) == 0o600
    assert length(nightly(backups)) == 14
    refute "nightly-2026-12-01.dump" in nightly(backups)
    assert File.read!(Path.join(backups, "pre-8b41d2f.dump")) == "PGDMP pre-ship"
    assert File.exists?(Path.join(backups, "pre-1111111.dump"))
    refute File.exists?(Path.join(backups, "pre-2222222.dump"))

    calls = File.read!(log)

    assert calls =~
             "argv: -Fc --no-password -f #{backups}/nightly-2026-12-15.dump.partial -U ontic_owner -h localhost -p 6543 -d ontic_prod"

    assert calls =~ "server user: robin, wait: 5"
    assert calls =~ "PGPASSFILE set"
    assert calls =~ "password escaped"
    refute calls =~ "PGPASSWORD set"
    refute calls =~ "CANARY-PG-OWNER"
    assert calls =~ "private"
    assert File.ls!(Path.join(dir, "runtime")) == []
  end

  @tag skip: only(:postgres)
  @tag spec: "ontic.deploy.req.nightly_backup"
  test "a failed or timed-out dump fails the job, kills pg_dump, and leaves backups intact", %{
    dir: dir,
    backups: backups
  } do
    before = Enum.sort(File.ls!(backups))

    {failing_dump, _log} = pg_dump(dir, 1)
    Ontic.TestEnv.put(Backup, pg_dump: failing_dump, dir: backups, password_file: false)
    assert {:error, reason} = perform_job(Backup, %{"date" => "2026-12-15"})
    assert reason =~ "pg_dump exited 1"
    assert Enum.sort(File.ls!(backups)) == before

    hung_dump = Path.join(dir, "pg_dump_hung")
    pid_file = Path.join(dir, "pg_dump.pid")

    File.write!(hung_dump, """
    #!/bin/sh
    printf 'PGDMP partial' > "$4"
    printf '%s\n' "$$" > "#{pid_file}"
    exec /bin/sleep 60
    """)

    File.chmod!(hung_dump, 0o755)

    Ontic.TestEnv.put(Backup,
      pg_dump: hung_dump,
      dir: backups,
      password_file: false,
      dump_timeout: to_timeout(second: 1)
    )

    assert {:error, "pg_dump did not finish: timeout"} =
             perform_job(Backup, %{"date" => "2026-12-15"})

    pid = pid_file |> File.read!() |> String.trim()

    assert eventually(
             fn -> System.cmd("/bin/ps", ["-o", "pid=", "-p", pid]) == {"", 1} end,
             1_000
           )

    assert Enum.sort(File.ls!(backups)) == before
  end

  @tag skip: only(:sqlite)
  @tag spec: "ontic.platform.sqlite_snapshot"
  test "a SQLite build saves its own file, keeps 7 of those and touches no other", %{
    backups: backups
  } do
    for day <- 1..14 do
      File.write!(Path.join(backups, "nightly-2026-12-#{pad(day)}.db"), "old")
    end

    # The options config/runtime.exs gives the Postgres dump change nothing.
    Ontic.TestEnv.put(Backup, dir: backups, pg_dump: "/nowhere", database: "ontic_prod", port: 1)
    others = backups |> File.ls!() |> Enum.reject(&String.ends_with?(&1, ".db"))
    # What a copy killed on an earlier night left.
    killed = Path.join(backups, "nightly-2026-12-13.db.0a1b2c3d.partial")
    File.write!(killed, "half")
    File.touch!(killed, System.os_time(:second) - 2 * 86_400)

    assert :ok = perform_job(Backup, %{"date" => "2026-12-15"})
    names = File.ls!(backups)
    saved = Enum.filter(names, &String.ends_with?(&1, ".db"))
    assert Enum.sort(saved) == for(day <- 9..15, do: "nightly-2026-12-#{pad(day)}.db")
    assert Enum.sort(names -- saved) == Enum.sort(others)
    assert Ontic.Repo.Snapshot.check(Path.join(backups, "nightly-2026-12-15.db")) == :ok

    # One that fails deletes nothing, no row either.
    before = File.ls!(backups)
    over = ended_watch!()
    File.mkdir!(Path.join(backups, "nightly-2026-12-16.db"))
    assert {:error, reason} = perform_job(Backup, %{"date" => "2026-12-16"})
    assert reason =~ "Could not copy"
    assert Enum.sort(File.ls!(backups) -- ["nightly-2026-12-16.db"]) == Enum.sort(before)
    assert Ontic.Repo.reload(over)

    assert :ok = perform_job(Backup, %{"date" => "2026-12-17"})
    refute Ontic.Repo.reload(over)

    # When the rows cannot go, the backup counts all the same.
    Ontic.Repo.query!("ALTER TABLE fact_sync_refused RENAME TO away", [], write: true)

    log =
      capture_log(fn -> assert :ok = perform_job(Backup, %{"date" => "2026-12-18"}) end)

    assert log =~ "Rows that are over stay until the next night"
  end

  defp ended_watch! do
    long_ago = DateTime.add(DateTime.utc_now(), -61, :day)

    Ontic.Repo.insert!(%Ontic.PrWatcher.Watch{
      repo_slug: "acme/shop",
      pr_number: 7,
      domain: :work,
      target_kind: :worker,
      target_ref: "shop-1",
      status: :merged,
      expires_at: long_ago,
      inserted_at: long_ago,
      updated_at: long_ago
    })
  end

  @tag skip: only(:sqlite)
  @tag spec: "ontic.platform.sqlite_snapshot"
  test "of the copies updates made, the newest 2 and the last hour's stay, old dumps go, and nothing else",
       %{backups: backups} do
    Ontic.TestEnv.put(Backup, dir: backups)
    sha = &String.pad_leading(Integer.to_string(&1, 16) |> String.downcase(), 7, "a")

    put = fn name, hours ->
      path = Path.join(backups, name)
      File.write!(path, "old")
      File.touch!(path, System.os_time(:second) - hours * 3600)
      name
    end

    # The newest are over an hour old, so both rules are seen to count.
    old = for n <- 1..5, do: put.("pre-#{sha.(n)}.db", 1 + n)
    long = put.("pre-#{String.duplicate("b", 40)}-0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d.db", 100)

    # What an earlier Postgres build left.
    dumps =
      for name <- ["pre-#{sha.(1)}.dump", "pre-#{sha.(1)}-drill.dump", "nightly-2025-01-02.dump"],
          do: put.(name, 15 * 24)

    others =
      for name <- [
            "before-first-facts.db",
            "before-four-merges.db",
            "before-history-lists.db",
            "before-history-lists.dump",
            "first-#{sha.(1)}-sqlite.db",
            "pre-release.dump",
            "pre-#{sha.(1)}.db-wal",
            "pre-#{sha.(1)}.db.txt",
            "pre-abc.db",
            "pre-release.db",
            "pre-#{sha.(1)}--a.db",
            "my-pre-#{sha.(1)}.db"
          ],
          do: put.(name, 1000)

    recent = put.("pre-#{sha.(9)}.dump", 13 * 24)

    folder = "pre-#{sha.(200)}.db"
    File.mkdir!(Path.join(backups, folder))
    File.touch!(Path.join(backups, folder), 1_000_000)
    link = "pre-#{sha.(201)}.db"
    File.ln_s!(Path.join(backups, "before-first-facts.db"), Path.join(backups, link))
    nightly_link = "nightly-2025-01-01.db"
    File.ln_s!(Path.join(backups, "before-first-facts.db"), Path.join(backups, nightly_link))

    before = File.ls!(backups)
    File.mkdir!(Path.join(backups, "nightly-2026-12-14.db"))
    assert {:error, _reason} = perform_job(Backup, %{"date" => "2026-12-14"})
    assert Enum.sort(File.ls!(backups) -- ["nightly-2026-12-14.db"]) == Enum.sort(before)

    assert :ok = perform_job(Backup, %{"date" => "2026-12-15"})

    assert Enum.sort(before -- File.ls!(backups)) ==
             Enum.sort([long | dumps ++ Enum.drop(old, 2)])

    assert Enum.all?(others ++ [recent, folder, link, nightly_link], &(&1 in File.ls!(backups)))

    young = for n <- 20..27, do: put.("pre-#{sha.(n)}.db", 0)
    assert :ok = perform_job(Backup, %{"date" => "2026-12-15"})
    assert young -- File.ls!(backups) == []
    assert Enum.take(old, 2) -- File.ls!(backups) == Enum.take(old, 2)
  end

  @tag spec: "ontic.deploy.req.nightly_backup"
  test "the prod config runs the backup at 30 3 * * * in the OS local zone" do
    home = Ontic.TestTmp.dir!("cron-home")
    config = Path.join(home, ".config/ontic")
    File.mkdir_p!(config)
    File.write!(Path.join(config, "secret_key_base"), String.duplicate("k", 64))
    File.write!(Path.join(config, "ontic_app.password"), "app-password-for-tests")
    Ontic.InstanceFixture.write!(home)

    prod = Ontic.InstanceFixture.runtime(home)
    plugins = prod[:ontic][Oban][:plugins]
    {Oban.Plugins.Cron, cron} = List.keyfind(plugins, Oban.Plugins.Cron, 0)
    assert {"30 3 * * *", Backup} in cron[:crontab]
    assert {"50 3 * * *", Ontic.Jobs.ProtocolCanary} in cron[:crontab]
    assert {"40 4 * * *", Ontic.Jobs.WorktreeSweep} in cron[:crontab]
    # Not in the hour of the backup.
    assert {"5,35 5,6 * * *", Ontic.Jobs.HistoryLists} in cron[:crontab]
    assert {"15,45 5,6 * * *", Ontic.Jobs.DatabaseShrink} in cron[:crontab]

    assert {"20,50 * * * *", Ontic.Jobs.WorktreeSweep, args: %{only: "merged"}} in cron[:crontab]
    assert {"*/15 * * * *", Ontic.Jobs.WorktreeSweep, args: %{only: "trash"}} in cron[:crontab]
    assert prod[:ontic][Ontic.Worktrees.Trash] == [whole: :os.type() == {:unix, :linux}]
    assert cron[:timezone] == LocalZone.name()
    assert prod[:elixir][:time_zone_database] == LocalZone

    now = DateTime.now!(LocalZone.name(), LocalZone)
    {{year, month, day}, {hour, minute, _second}} = :calendar.local_time()
    assert {now.year, now.month, now.day, now.hour} == {year, month, day, hour}
    assert abs(now.minute - minute) <= 1

    local = DateTime.new!(~D[2026-12-15], ~T[03:30:00], LocalZone.name(), LocalZone)
    utc = DateTime.shift_zone!(local, "Etc/UTC")

    assert :calendar.universal_time_to_local_time(NaiveDateTime.to_erl(utc)) ==
             {{2026, 12, 15}, {3, 30, 0}}

    assert DateTime.add(~U[2026-12-04 22:52:37Z], 30, :second, LocalZone) ==
             ~U[2026-12-04 22:53:07Z]
  end
end
