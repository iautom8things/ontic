# .spec

Ancora specs for Ontic. `specs/` holds one subject per file (spec-meta, spec-requirements, spec-scenarios, spec-verification blocks). `decisions/` holds accepted architecture decisions.

Source: the approved plan in the vault, runs/20261204-105845-claude (05-refined-plan.md, its stage docs, 06 and 07).

Verification: `mix precommit` (CI gate, includes `mix spec.validate`), then `mix spec.check --base <base-sha>` for the change set. Host tiers on homebox: `make gates-host` and `make e2e` (zero tests counts as failure).
