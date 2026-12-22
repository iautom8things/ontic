---
id: ontic.decision.ledger_transact
status: accepted
date: 2026-12-04
affects:
  - ontic.ledger
  - ontic.look
  - ontic.ontology
  - ontic.agents
  - ontic.attention
---

# Every audited write goes through Ledger.transact; change_rows keep old values; broadcasts come from pg_notify

## Context

The spec asks for an audit log and history of every change, project and agent definitions included: who or what made it, when, and from which source. Architecture 03 §4.1 designed `Ontic.Ledger.transact/3`. It inserts one `changes` row, sets `ontic.change_id` with `set_config(..., true)`, runs the caller's writes, and broadcasts after it returns. A trigger refuses any write to an audited table without that setting.

The red team found four holes in that design.

- 04a T4 and 04b T3: a setting made with `is_local = true` lasts until the top-level transaction ends, and releasing a savepoint keeps it. 04b checked this on homebox's Postgres 17. The Ecto SQL sandbox turns every `Repo.transaction` in a test into a savepoint, so after the first ledgered write in a test, any later write that skips the ledger passes the trigger. Production has the same shape inside an Oban job's transaction or an `Ecto.Multi`. The broadcast also fired at the savepoint release, before the outer commit, so a page could show a change that then rolled back.
- 04a T5: many rows change in place (fact status and review, projects, pending items, every hold transition). The trigger checked only that some change id was set, so the audit could not say what an update changed, and projects had no history at all.
- 04a T19: the release runs with distribution off, so a write from `bin/ontic eval`, psql or a data migration reached Postgres but never the look cache or an open page.
- 04a T18: screening of agent-written text had gaps.

Stage A2 names this record as its ADR.

## Decision

- Every write to an audited table goes through `Ontic.Ledger.transact/3`. No code writes an audited table through the Repo directly. The audited list holds facts, fact_sources, nodes, sources, kinds, link_kinds, conflicts, projects, agents, agent_versions, look_tokens, look_versions, pending_items and holds, and later tables such as attention_acks join it.
- Before it opens the transaction, `transact/3` passes every declared agent-writable text field of the rows it will write through `Ontic.Secrets`. That behaviour pipes text to `secret-scan scan --json`. A finding, non-JSON output, an unexpected exit or a timeout is a refusal with a reason the agent can read.
- Inside the transaction it inserts one `changes` row (actor kind owner, agent, system or backfill; actor id; session and turn for an agent; reason; evidence source), sets `ontic.change_id` with is_local, and restores the previous value in an `after` block.
- It refuses nesting through a process marker. A caller that needs several writes under one change passes `within: change`.
- `ontic_require_change` runs before every INSERT, UPDATE or DELETE on an audited table. It refuses a write without a change id and refuses every DELETE.
- An AFTER INSERT OR UPDATE trigger on every audited table writes `change_rows` (change_id, table_name, row_id, op, old jsonb, project_id, at) with the old row, leaving out `holds.payload`.
- `changes` is insert-only. `agent_versions` and `look_versions` refuse UPDATE.
- An AFTER INSERT trigger on `changes` calls `pg_notify` with the change id, the tables touched and the project id. `Ontic.Ledger.Listener` holds its own `Postgrex.Notifications` connection and broadcasts on `look`, `project:<id>`, `attention` and the list topics. No other code broadcasts a committed change.
- Undo and restore are new writes that point at the change they reverse. Nothing on an audited table is deleted.

## Consequences

- A write that skips the ledger fails at the database, from any connection, role or VM. One CI test writes through the ledger and then does a raw insert in the same test body, which must raise. A schema check over `pg_trigger` fails when an audited table lacks either trigger.
- The history of any row, a project included, reads its old values from `change_rows`. Agent definitions and the look keep their own version tables on top.
- Postgres delivers notifications only on commit. A rolled-back change never reaches a page, and a commit from psql, a migration or `POST /ops/look` reaches every page and refreshes the look cache. A3b's live gate uses `POST /ops/look` for this reason.
- Draft text lives only in `holds.payload`. History does not copy it.
- An Oban job cannot wrap `transact/3` in its own `Repo.transaction`. It passes `within:` or calls the ledger once.
- Every write that carries agent text costs one secret-scan call, and a scan that fails blocks the write.
- The listener needs a connection of its own, and gates-host tests it outside the sandbox.
- `change_rows.project_id` lets a project's history move with it when federation lands.
