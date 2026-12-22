---
id: ontic.decision.house_model
status: accepted
date: 2026-12-11
affects:
  - ontic.house
  - ontic.domains
  - ontic.web.shell
---

# Ontic's own model is one pick per host, run with no tools and guarded by the launch rule

## Context

The owner wants threads and projects to name and describe themselves. A full agent session reloads Claude Code's system prompt, the house lines and the ontic MCP on every run, which costs thousands of input tokens for a six-word title. An `instances` column would live in the row `Ontic.Instances.local!/0` caches. A title or description that summarizes personal text must never reach a work profile, and Ontic must never rewrite what the owner or an agent wrote.

## Decision

Keep the pick in a singleton `house_model` table, audited, so each pick is one ledger change by the owner; each host's database makes it per host. Run it through `Ontic.House.Runner` as Ontic's own process: Claude with `--tools ""`, no MCP servers, no setting files, hooks off and its own system prompt; Codex with `exec --ephemeral` read-only and no MCP servers. Offer only Claude and Codex, since Antigravity and Grok cannot turn their tools off. Serve an input only when `Ontic.Domains.allowed?/2` lets the pick's profile run its domain. Record who wrote each title and description in a source column, and let Ontic rewrite only its own and a first message's. Count runs in an unaudited `house_runs` table, so the cap and the settings card read it without a ledger change per run.

## Consequences

A title costs under 2,000 input tokens. A work pick at home leaves personal threads and projects as they are, and the settings card says so. Existing titles count as the owner's. Codex still fires its own hooks on `exec`: the flag that skips them also skips the user's config, which the owner's shell rules refuse.
