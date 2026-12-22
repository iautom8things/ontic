---
id: ontic.decision.people_accounts
status: accepted
date: 2026-12-07
affects:
  - ontic.people
---

# Give each external account one optional person node

## Context

Slack sources identify their authors by account id. Names can change or coincide, and the message history provides no workspace id yet.

## Decision

Use shape A, an accounts table keyed by system, workspace and external id. Uniqueness includes a null workspace. Each account has a single nullable `node_id` for its holder, and a person can hold several accounts. Each account records whether it is a bot and its first and last observation times.

Later stages link accounts on an exact id only. An email can propose a link for review.

## Consequences

Slack messages can point to an account before its holder is known. Sources can share an account independently of how many facts cite them. There is no names, handles or email storage in this stage.
