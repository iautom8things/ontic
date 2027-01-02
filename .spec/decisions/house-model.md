---
id: ontic.decision.house_model
status: accepted
date: 2026-12-11
affects:
  - ontic.house
  - ontic.domains
  - ontic.web.shell
---

# Ontic's own model is one pick per host, run with no tools

## Context

The owner wants threads and projects to name and describe themselves. A full agent session reloads Claude Code's system prompt, the house lines and the ontic MCP on every run, which costs thousands of input tokens for a six-word title. An `instances` column would live in the row `Ontic.Instances.local!/0` caches. Ontic must never rewrite what the owner or an agent wrote.

## Decision

Keep the pick in a singleton `house_model` table, audited, so each pick is one ledger change by the owner; each host's database makes it per host. Run it through `Ontic.House.Runner` as Ontic's own process: Claude with `--tools ""`, no MCP servers, no setting files, hooks off and its own system prompt; Codex with `exec --ephemeral` read-only and no MCP servers. Offer only Claude and Codex, since Antigravity and Grok cannot turn their tools off. The owner's saved pick reads both domains. A default on a work profile leaves personal text alone while the machine has another login. Record who wrote each title and description in a source column, and let Ontic rewrite only its own and a first message's. Count runs in an unaudited `house_runs` table, so the cap and the settings card read it without a ledger change per run.

Amended 2027-01-01 (ontic.house.req.reads_reply): the same model also reads the few replies whose words can mean that something waits on the owner, and says yes, no or unsure. For these runs a pick the owner saved reads only the domain of its login, and they stay out of the daily cap, since they serve the owner's list and not a name.

## Consequences

A title costs under 2,000 input tokens. Existing titles count as the owner's. Codex still fires its own hooks on `exec`: the flag that skips them also skips the user's config, which the owner's shell rules refuse.

## Changed on 2027-01-01

A saved pick read both domains, whatever its login was marked, and nobody could set one for each. The owner now picks a model for Work and one for Personal, in `job_models`, one row per job and domain, so that other jobs can follow. A login marked with the other domain is not offered. Without a pick, or while its login cannot run, a domain is on Automatic, so nothing stops. The old pick stays for the domain of its login. `house_model` is kept unread for an Ontic that goes back.

The same table then took the pick for new threads and workers. Whether an agent follows it is a field on the agent and not worked out from its versions each time, so its page can set it both ways. The migration let only those follow that Ontic made and nobody had changed since. In doubt an agent has its own, so none changes its model by surprise.

## Changed on 2027-01-02

A starter install ran no small jobs until its owner picked a model. Nothing told the owner so, and a plain word check then decided which replies wait on them. Automatic is now the same on every install: Claude Haiku on a signed-in Claude login that may read the domain. A starter keeps its lower limit of 50 runs a day. Who wants none of it picks Off, for each domain.
