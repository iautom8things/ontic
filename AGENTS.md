# Ontic

## UI changes

- Before a UI change, read `docs/design/STYLE.md`. Its rules are orders. `docs/design/LESSONS.md` is history, so only search it for the component you change. The shared components are in `OnticWeb.Components.Controls`, `OnticWeb.Components.Surfaces` and `OnticWeb.CoreComponents`. `mix ontic.lint.controls` names the one to use for anything drawn by hand.
- Every time a page shows goes through `Ontic.Stamp`, which follows the reader's 12 or 24-hour clock.

## Public repository

This repository is public. A push publishes every commit it carries, including files a later commit removes.

- Keep ticket ids, ticket links, local paths, host names and private screenshots out of commits, branch names, tags, PR titles, PR bodies and PR comments. Say what changed and why in words an outside reader can follow. The same goes for links to agent sessions.
- Start a PR body with one sentence that says what changes for someone who uses Ontic. The changelog is made from it.
- Put the PR link on the ticket. Never put the ticket on the PR.
- Never run `bw init` in this checkout. It creates a ticket branch here, and tickets live on a private board.
- If a push hook refuses a commit, fix that commit and push again. Never pass `--no-verify`. A later commit that removes the text still publishes it.

## Tests

- On a branch, run the test files you touched and one round of the fast checks: `MIX_ENV=test mix do compile --warnings-as-errors + format --check-formatted + ontic.lint.migrations + ontic.lint.literals + ontic.lint.controls + ontic.lint.tests + spec.validate`. Leave the whole suite (`make gates`, `mix precommit`) to CI, which runs it on both databases. A release needs that pass and runs no tests again.
- CI cannot run the `:host` tests. If you change `lib/ontic/runtime/`, `lib/ontic/harness/`, `lib/ontic/mcpd/` or `gate_controller.ex`, run the host tests that cover it with `make host-tests TEST_ARGS=test/host/FILE` before you open the pull request.
- Baseline seeds (`Ontic.Ontology.Seeds.run!/0`) are pre-committed once in `test/test_helper.exs`. Never `UPDATE` pre-committed seed rows (`triage`, `triage-pm`, `chief-of-staff`, seeded `pending_items`) in `async: true` tests; create fresh projects/agents instead. Empty-DB tests must be `async: false` and call `Ontic.DataCase.truncate_seeds!/0`.

## Database

- After you add a Postgres migration, write its twin with the same version in `priv/sqlite/migrations`. `mix ontic.sqlite.baseline --check` fails without one.