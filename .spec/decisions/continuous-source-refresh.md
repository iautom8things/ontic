---
id: ontic.decision.continuous_source_refresh
status: accepted
date: 2026-12-10
affects:
  - ontic.backfill
  - ontic.people
---

# Sources refresh on a schedule, ingest only, with marks outside the ledger

## Context

ontic.backfill.refresh_on_ask_only kept every refresh behind a session's call, so the PM's briefs and Since went stale between asks, and Slack thread replies, where most of the discussion happens, never came in at all. Each refresh also wrote its high-water marks into `projects.refresh_marks`, an audited column, so every move copied the project's whole old and new row into `change_rows`. A timer on that path would have grown the ledger on every tick. The refresh read up to 5 pages of 200 messages per channel each time, whatever the mark said.

The rule's real worry was cost and surprise: a timer that starts extractor sessions spends model quota and opens items the owner did not ask for.

## Decision

`Ontic.Jobs.SourceRefresh` refreshes every project's approved Slack, bw and artifact sources every 20 minutes. It is one self-scheduling Oban job on the `sources_refresh` queue, with no cron entry. A migration queues the first run, and approving a source list or a `sources.refresh` call starts the chain again if it stopped. Each run queues the next before it reads any source, so a crash mid-run never ends the chain. A refresh only adds `sources` rows and moves marks. It never starts a backfill extraction and never opens a pending item; Since and the PM's briefs show what came in. ontic.backfill.refresh_on_ask_only is rewritten in place to say exactly that: no timer starts an extraction.

Marks move to a new `source_marks` table, one row per project and key, which is not audited. Reads fall back to `projects.refresh_marks` for marks written before, and nothing writes that column again.

Slack reads ask mcpd for only the days back to the mark (mcpd turns its day window into Slack's `oldest`) and stop paging at the first page that reaches the mark. A thread parent under 14 days old whose reply count changed since its mark gets its new replies read. The reply count comes from mcpd's `↗N replies` mark in its history layout. A thread Ontic already follows (it has a mark under 14 days old) is read whenever its parent is older than the pages the run read, since its count is not in view. Both together stop at 50 threads per channel per run, newest parent first. A Slack rate limit stops the remaining Slack reads for that run, and the next run waits twice as long, up to 8 times the cadence.

The job reads bw in the project's own domain, never all boards, so a work project's list cannot read a personal board. Jira reads need a session's profile (ontic.domains.req.jira_work_only), so the job never refreshes Jira, and `sources.refresh` still does.

A refresh observes each author once per run, over the earliest and latest time it saw them, so a busy channel moves an account's `last_seen` once per tick. Jira reporters become `jira_user` accounts. Linking an account to a person stays the owner's explicit act, refused across domains (ontic.people.req.link_account_domain_safe).

## Consequences

Sources stay within about 20 minutes of Slack without the owner asking, and thread replies arrive as sources of their own. A quiet channel costs one history call per run. The ledger no longer grows with marks. Extraction still runs only when the owner starts a backfill, so the schedule spends no model quota. Jira stays as current as the last session that refreshed it. A followed thread whose parent has scrolled out of view costs one replies call per run until it is 14 days old. A thread whose first reply comes after its parent has scrolled out of view before any run saw a reply count is missed.
