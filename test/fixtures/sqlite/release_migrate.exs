# Run by the SQLite release test in a VM of its own, since a release migrates
# before the app starts. The argument is a folder for the database, with no
# password file in it.
[dir] = System.argv()

Application.put_env(:ontic, Ontic.Repo,
  database: Path.join(dir, "ontic.db"),
  pool: Ontic.Repo.Pool,
  priv: "priv/sqlite",
  log: false
)

:ok = Ontic.Release.migrate()
:ok = Ontic.Release.migrate()
:ok = Ontic.Release.bootstrap_claim(config_dir: dir, browser_port: 1)
