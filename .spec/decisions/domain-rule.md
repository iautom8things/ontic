---
id: ontic.decision.domain_rule
status: accepted
date: 2026-12-04
affects:
  - ontic.domains
  - ontic.agents
  - ontic.runtime.session
  - ontic.ontology
  - ontic.attention
  - ontic.workers
  - ontic.tools
---

# The domain rule is enforced in code at launch, in pickers and on reads, with the owner's profile-domain table

ontic.decision.owner_picks_any_login supersedes the refusals below. The profile table, the scoped reads and the tools stand.

## Context

The spec defines a domain as a label on projects and accounts: work (Northwind) and personal, for now. Personal accounts may serve work projects. Work accounts never serve personal projects. The app enforces that rule in code and refuses to run a personal project's agent on a work profile. A domain is not a profile.

Architecture 03 §4.4 wrote `Ontic.Domains.allowed?/2` and counted an unmapped profile as work, the safe side. Red team 04a T11 found the rule advisory in practice: agents could change its inputs through `projects.update` and `agents.update`, reads were not scoped, and Recovery relaunched without checking again. 05 answered with readings 7, 8 and 9 and guessed the profile domains in reading 10.

In review (07), the owner gave the profile domains, which replace reading 10. Codex `team` is personal, where reading 10 had work, and Grok's personal profile is personal by its name, where reading 10 counted it as unmapped.

## Decision

- `Ontic.Domains.allowed?(project, profile)`: with no project (the chief of staff), only a personal profile is allowed. A personal project needs a personal profile. A work project runs on any profile. `domain_of({harness, name})` reads `profile_domains`, and an unmapped profile counts as work.
- `profile_domains` is seeded with the owner's table. A profile added later and left unmapped counts as work.

| Harness | Profile | Domain |
| --- | --- | --- |
| Claude | work | work |
| Claude | k3 | work |
| Claude | personal | personal |
| Codex | work | work |
| Codex | team | personal |
| Codex | personal | personal |
| Grok | personal | personal |
| Antigravity | the one account | personal, and work on a host that serves work only (2026-12-28) |

- At launch: `Runtime.start_session/2`, the only launch path, refuses with "Work profiles never run personal projects."
- In pickers: the agent page's Runs on grid, the worker setup object and the quota Retry list disable the options the rule forbids, with the same sentence.
- On reads: for a session on a work profile, every agent read tool, the context block and the handoff drop personal-domain rows. The chief of staff runs on a personal profile and reads both domains.
- Fields only the owner changes: a project's domain, profile domains, and an agent's permission, profile, tools and mcpd mounts. An agent's change to any of them becomes a `field_change` hold and a pending item they approve with one tap, and approval applies it through the ledger. A project an agent creates starts in the personal domain.
- `sources.read` for Jira runs only on a work profile.
- A property test walks every profile and project pair, and another enumerates the callers of `start_session/2`.

## Consequences

- No agent can switch the rule off by editing its inputs, and no launch path skips it: Recovery, evals, extractors, workers and retries all pass the check.
- Personal facts never reach a work account's model context. The work laptop's instance will need the same one-way rule when federation lands.
- Triage, a work project, runs on any profile. The chief of staff always needs a personal profile.
- Codex `team`, Grok's personal profile and the Antigravity account can run personal projects.
- A new profile runs work projects at once and personal projects only after the owner maps it.
- Changes to the guarded fields wait for the owner instead of acting and reporting.
- A project an agent creates starts personal, so a work account cannot run its agents until the owner marks the project work.
- The triage PM refreshes from Jira only on a work profile. On other profiles the tool says so and refreshes the rest.
