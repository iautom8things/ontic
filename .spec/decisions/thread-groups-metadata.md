---
id: ontic.decision.thread_groups_metadata
status: accepted
date: 2026-12-09
affects:
  - ontic.thread_groups
  - ontic.tools
  - ontic.web.shell
---

# Thread groups are view metadata on stable targets, with no ledger and no hold

## Context

The owner and their agents gather related threads into named groups for the rail and /threads. A group changes nothing an agent does or can reach. Rows name threads by slug, and an agent's slug can change. Home's LiveView assigns sit at their byte ceiling.

## Decision

Keep groups in two unaudited tables, as project threads are: thread_groups and thread_group_members. A member names exactly one stable target (agent_id, thread_id or ticket_ref), and a thread sits in at most one group. `thread.group` writes only these rows, so the floor allows it with no hold and no domain fence; a work session still sees only work threads through it. The rail reads the groups into its own component assigns, never into a page's.

## Consequences

Renaming an agent keeps its group, and deleting a thread or agent drops its membership. Group changes leave no ledger history and no Undo. Grouping costs Home's assigns nothing; each connected page with the rail reads the groups in one more query.
