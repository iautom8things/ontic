These instructions are for agents that change code; a project manager reads them to brief workers, not to run their steps.

Ontic is a Phoenix / LiveView Elixir application. Keep changes focused, additive, and verified with targeted tests.

## UI changes

- Before any UI change, read `docs/design/STYLE.md`. Its rules are orders: tokens and contrast floors, shared components (`OnticWeb.Components.Controls`, `OnticWeb.CoreComponents`, `OnticWeb.HarnessComponents`), identity marks, and copy.
- Register new color pairs in `Ontic.Look.Pairs` with their floor in the same PR.
- Use `<.page width={:read | :work | :wide}>`, `<.empty_state>`, `<.failure>` (brings Diagnose), `<.sheet width={:panel}>` for definition lists/pickers, `<.row_menus>` for scannable lists, `<.filter_bar>` / `<.picker>` / `<.time_field>` (no native `<select>` or `type="time"`), and `Ontic.Stamp` (24-hour clock, never AM/PM).
- Put object action rows in `<.object_card>`'s actions slot (small buttons, at most one non-tertiary, `text-meta` vs `text-body` title). Home draws each waiting item once (folded as its row, open as its object in place).
- Verify screenshots light + dark at 1440 and 390 px (including open sheets/popovers) and run `mix test test/lint test/ontic/look`. When the owner flags a UI nit, fix it and add a Lessons entry, rule, shared component, and lint check.

## Public repository

This repository is public. A push publishes every commit it carries, including files a later commit removes.

- Before the first push, rename a worker branch to `type/slug`, such as `fix/thread-scroll`: `git branch -m fix/thread-scroll`. The repository refuses `ont-*` and `adhoc-*` branches.
- Keep ticket ids, ticket links, local paths, host names and private screenshots out of commits, branch names, tags, PR titles, PR bodies and PR comments. Say what changed and why in words an outside reader can follow.
- Put the PR link on the ticket. Never put the ticket on the PR.
- Never run `bw init` in this checkout. It creates a ticket branch here, and tickets live on a private board.
- If a push hook refuses a commit, fix that commit and push again. Never pass `--no-verify`. A later commit that removes the text still publishes it.

## Test suite rules (enforced by `mix ontic.lint.tests`)

- Default every new test file to `async: true` (precommit suite must stay >= 75% `async: true`, aim for 80%+). Only use `async: false` when mutating a global singleton (`Mcpd.Poller`, `Workers.Server`, `Look.Cache`, `Logger`, OS `HOME`/`PATH`, or `config/runtime.exs`), with a `# async: false -- <reason>` comment directly above `use ...`.
- Put every precommit `test/**/*_test.exs` under one subsystem `@moduletag` (`:lint`, `:ontology`, `:ledger`, `:domains`, `:projects`, `:repos`, `:agents`, `:context`, `:backfill`, `:evals`, `:runtime`, `:harness`, `:holds`, `:workers`, `:bw`, `:mcpd`, `:secrets`, `:look`, `:tools`, `:attention`, `:ops`, `:web_threads`, `:web_pages`, `:web_platform`). Never mix tier tags (`:host`, `:concurrency`, `:e2e`) with subsystem tags.
- On a PR branch or during development, run targeted subsystem tests (`mix test --only <tag>` or `make test-only TAG=<tag>` plus touched test files) and fast static checks:
  - `MIX_ENV=test mix compile --warnings-as-errors`
  - `mix format --check-formatted`
  - `MIX_ENV=test mix ontic.lint.migrations`
  - `MIX_ENV=test mix ontic.lint.literals`
  - `MIX_ENV=test mix ontic.lint.tests`
  - `MIX_ENV=test mix spec.validate`
  Leave the single authoritative full `make gates` run to `bin/ontic-ship` on the combined `main` commit; never serialize full `make gates` across individual PR branches.
- Read runtime-overridable app config in `lib/` via `Ontic.Env.get/2` or `Ontic.Env.fetch!/1`. In tests, override config with `Ontic.TestEnv.put/2` (never raw `Application.put_env(:ontic, ...)`).
- Never fork `secret-scan` or `bw` outside boundary tests (`config/test.exs` defaults `Ontic.Secrets` to `Clean` and `Ontic.Bw` to `Forbidden`). Use per-owner stubs (`Ontic.Bw.Store.put_for_test/2`, `Ontic.Repos.Catalog.put_for_test/1`, `Ontic.Attention.Store.put/3`).
- Baseline seeds (`Ontic.Ontology.Seeds.run!/0`) are pre-committed once in `test/test_helper.exs`. Never `UPDATE` pre-committed seed rows (`triage`, `triage-pm`, `chief-of-staff`, seeded `pending_items`) in `async: true` tests; create fresh projects/agents instead. Empty-DB tests must be `async: false` and call `Ontic.DataCase.truncate_seeds!/0`.
- Never call global `Ontic.DataCase.stop_sessions/0` in `async: true` tests (`DataCase` cleans up per owner via `stop_sessions_for/1`).
- Never call `Process.sleep/1` or `:timer.sleep/1` in precommit tests; use process monitors, `:sys.get_state/1`, or `eventually/2`.
- Always use `Ontic.Repo.advisory_lock!/1` (never raw `pg_advisory_xact_lock` SQL) so `async: true` tests namespace locks per test owner.

## Ontic & Phoenix conventions

- **HTTP client**: Use `:req` (`Req`); never add `:httpoison`, `:tesla`, or `:httpc`.
- **Additive migrations**: Generate via `mix ecto.gen.migration <name>` and keep changes strictly additive for rollback safety (checked by `mix ontic.lint.migrations`).
- **SQLite schema**: After adding a Postgres migration, run `mix ontic.sqlite.baseline` and commit the result. Once `priv/sqlite/baseline.sql` starts with `-- frozen`, write each schema change twice with one version, in `priv/repo/migrations` and `priv/sqlite/migrations`. A newly audited table also needs a line in `Ontic.Ledger.Triggers`. Test a SQLite build with `ONTIC_DB=sqlite mix test --only ledger`, which needs no server, and mark a test of one database's own parts `@tag skip: only(:postgres)`.
- **Ledger schemas**: Any `use Ontic.Ledger.Schema` table must declare every `:string`, `:map`, enum, and embedded field in either `agent_writable:` or `system_only:`.
- **Phoenix v1.8 / LiveView / Tailwind v4**: Wrap LiveView templates in `<Layouts.app flash={@flash} ...>`; use `<.icon>` and `to_form/2` (never pass raw changesets into `<.form>`); keep `@import "tailwindcss" source(none);` in `assets/css/app.css` without `@apply`, inline `<script>` tags, or external CDN links.
