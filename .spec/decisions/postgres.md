---
id: ontic.decision.postgres
status: accepted
date: 2026-12-04
affects:
  - ontic.platform
  - ontic.access
  - ontic.ledger
---

# Postgres 17 with Oban OSS, UUIDv7 keys, and ontic_prod locked to two password roles

## Context

Ontic needs an audit that no writer can skip, several writers at once (live sessions, up to four workers, backfill extractors, the attention refresh and Oban), job dispatch, fuzzy name search, and a way to move one project's rows to the work laptop when federation lands. Speed did not decide the store: the prior-art benchmark answered one-hop queries in 0.14 ms on SQLite at 50,000 facts.

Architecture 03 §2 picked Postgres 17 for the rest. A transaction-local setting lets a trigger refuse a write that has no change record, and SQLite has no such setting. Row locks do not serialize the writers. Oban's Basic engine dispatches on LISTEN/NOTIFY. tsvector and pg_trgm cover search and entity matching. UUIDv7 ids never collide when rows move between instances. Postgres 17 already runs under brew services on homebox and starts at login. The machine also has an Oban Pro hex repo configured, which looks like a Northwind license, so a personal project stays on Oban OSS.

03 planned local trust auth with no password. Red team 04a T3 showed that this breaks the audit claim. homebox's pg_hba.conf has `local all all trust` and `host all all 127.0.0.1/32 trust`, every agent runs as the owner's OS user, and Homebrew's initdb makes that user a superuser. Any agent could open `psql ontic_prod`, set `session_replication_role = replica`, disable triggers, or edit `changes`, which had no trigger of its own. 05's decisions table took the 04a T3 fix.

## Decision

- Postgres 17 under brew services on homebox, with databases ontic_dev, ontic_test and ontic_prod. Oban OSS on the Basic engine.
- UUIDv7 primary keys generated in Elixir (Ecto's v7 generator if the locked Ecto has one, else `uniq`). Timestamps are `utc_datetime_usec`. Enums are text columns with check constraints. Queries order by `inserted_at` or a seq, never by id.
- `bin/ontic-db-setup` is idempotent. It creates two roles: `ontic_owner` owns the tables and runs migrations, and `ontic_app` runs the release as neither superuser nor table owner, since an owner can disable its own triggers. It writes ontic_prod lines into pg_hba.conf ahead of the trust lines: scram-sha-256 for the two roles, then reject for everyone else, on the local socket and on 127.0.0.1. It reloads Postgres and writes both passwords to ~/.config/ontic/ with mode 600. The release reads them at boot, so a reboot needs no Touch ID.
- `ontic_app` has no UPDATE, DELETE or TRUNCATE on `changes` and no DELETE or TRUNCATE on any audited table.
- ontic_dev and ontic_test keep trust.
- Stage W adds ~/.config/ontic/ to warden's guarded paths and a Bash clause that flags commands naming ontic_prod.
- Migrations are additive within a release. A column is dropped one release after the code stops reading it. `ontic.lint.migrations` in `mix precommit` refuses drops, renames, type changes and NOT NULL without a default, unless the migration carries `@delayed_drop` naming the release that stopped reading the column.
- Backups are `pg_dump -Fc`: one before every ship, which goes after 14 days unless it is one of the newest 2, and a nightly Oban cron at 03:30 that keeps 14.

## Consequences

- The ledger triggers hold against any connection to ontic_prod, not only against Ontic's code. A0's host test proves the OS user is refused on ontic_prod and that `ontic_app` connects.
- A superuser can still alter ontic_prod from another database. That stays accepted: the threat model is cooperative, fallible agents, and warden flags commands that name ontic_prod.
- Two passwords live in ~/.config/ontic/ at mode 600, and the release cannot reach ontic_prod without them.
- Postgres sits in the boot order before Ontic. The Repo retries until Postgres answers, and launchd's KeepAlive covers a slow start.
- A rollback always meets a schema the old release can read, because the lint refuses destructive migrations.
- Row ids carry no order. Code that needs order reads `inserted_at` or a seq.
- A pg_upgrade from 17 to 18 will come someday, and the work laptop needs its own Postgres when federation lands.
