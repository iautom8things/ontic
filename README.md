# Ontic

One truth across every model and machine. Chats fade. Decisions stay.

Ontic runs on your computer. Attach a Git checkout, review a decision from
its README and keep the source beside it. A worker can pick up the same
decision in another session. Each project gets a local Beadwork board.

## Quick start

Use a published build for your platform. On macOS with the tap available, run

```sh
brew install iautom8things/tap/ontic && ontic start
```

On glibc Linux, choose the signed x86_64 or arm64 tarball. On either system,
you can download the versioned installer. Verify the script and obtain the
release key independently before use. Follow the [install guide](docs/install.md)
for checksums, the first owner login and your first project.

Ontic keeps its data in one SQLite file and needs no database server. An older
install on Postgres can [move to SQLite](docs/updates-rollback.md#move-from-postgres-to-sqlite).

Read the [platform matrix](docs/platform-matrix.md) and
[native CLI guide](docs/native-harnesses.md) before choosing a model.
[One lead](docs/one-lead.md) is for a project on several machines.
[Worktrees](docs/worktrees.md) says where workers run and what puts their
folders away. [Command routines](docs/command-routines.md) run your scripts on a
schedule.
Keep a [verified backup](docs/backup-restore.md) before
[updating or rolling back](docs/updates-rollback.md).

## Contributing

Install Git, Go 1.26, the versions in `.tool-versions` and PostgreSQL 17.
Start PostgreSQL with a development login that can create databases.
From a fresh public checkout, run these commands in a local terminal.

```sh
mix deps.get --check-locked
mix setup
mix phx.server
```

Setup builds the pinned Beadwork CLI, initializes the development instance
under `tmp/dev` and prints a single-use owner code. Keep the terminal private.
Open http://127.0.0.1:4000/setup within ten minutes. Enter the code, an email
and a password. If the code expires, stop the server and run `mix setup` again.
Keep the instance config with its database.

A linked git worktree has its own databases and port. Run `mix setup` there
once before `mix phx.server`, which prints its address. `mix test` needs no setup.

In Projects, select a local Git repository with a commit. Review the folder
and add a local board. The public checkout uses the built-in secret scanner.

| Tier | Command | Scope |
| --- | --- | --- |
| Starter | `mix test` | Tests included in the checkout |
| Fixtures | `mix ontic.scan.fixtures` | Built-in offline scanner |
| Full development checkout | `make gates` | Compilation, format, lints, specs and partitioned tests |
| Host | `make gates-host` | Fixture scan, host and concurrency tests |
| End to end | `make e2e`, `make e2e-agy` | Provider sessions on a configured test host |

The public source snapshot includes starter tests. The full development
checkout also carries host fixtures and private deployment tests.
See the [build instructions](docs/local-install.md) and
[onboarding trial](docs/onboarding-trial.md).

## License

Ontic uses the [Apache License 2.0](LICENSE). See [NOTICE](NOTICE) for
third-party credits, including Beadwork.
