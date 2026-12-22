---
id: ontic.decision.spec_gate
status: accepted
date: 2026-12-04
affects:
  - ontic.platform
---

# Ancora reads lib as production code, and subjects or files no tagged test can reach yet carry info-level overrides with reasons

## Context

Stage A0 adds Ancora to the Phoenix scaffold. `mix spec.check` fails on warnings. At A0 only ontic.platform, ontic.access and ontic.look have code, so the other 21 subjects have empty derived sets (`derived/unanchored_subject`). Several lib files have no tagged test that calls them: the OTP application callback, a schema macro that expands at compile time, modules reached only over HTTP, and the Phoenix generator's components, layouts and error views, which no route renders until A3a (`change/uncovered_file`). Ancora reads `elixirc_paths` from mix.exs by default, which in test includes test/support.

## Decision

- `.spec/config.yml` sets `default_base: origin/main`. `lib_paths` is `lib` only, so helpers under test/support count as test code.
- A subject with no production code yet carries a per-subject override of `derived/unanchored_subject` at info with its reason. The stage that lands the subject's first code and tagged tests deletes the override in the same diff.
- A lib file that no tagged test reaches statically carries a file override of `change/uncovered_file` at info that names what reaches it. A stage that adds a tagged test reaching the file deletes its override.
- `mix precommit` runs `mix spec.validate`. CI runs the same checks. `mix spec.check --base origin/main` runs before review, in a checkout that holds every spec. Public CI can't run it: the deploy specs are private, so public tests that tag them would fail every pull request.

## Consequences

- The gate stays strict for subjects that have code: drift, growth and shrink still fail a diff that does not acknowledge them.
- Each later stage's diff shrinks the override list, so a forgotten override shows up as a line that names a subject with code.
- An override hides a real gap only for as long as its reason stays true, and the reason says what would end it.
