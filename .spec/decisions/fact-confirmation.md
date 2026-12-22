---
id: ontic.decision.fact_confirmation
status: accepted
date: 2026-12-04
affects:
  - ontic.outbox
  - ontic.attention
  - ontic.ontology
  - ontic.backfill
---

# Sign-off in Ontic or an unchanged mcpd inbox approval, and a report thumbs up, confirm facts; Slack DM approvals, edited drafts and the digest thumbs up do not

## Context

The spec lets reversible facts go in directly. The agent reports them for a thumbs up or a correction, unreviewed facts stay usable, and answers mark them as unreviewed. When an agent drafts an outbound report, its mcpd card lists the unconfirmed facts it cites, and approving the card confirms them. Open Question 2 groups the backfill's facts into one digest.

A confirmed fact carries weight. An agent can change it only with evidence, and the change raises a "Changed by agent" pending item. The red team found the confirmation rule unclear in three places.

- 04a T13: mcpd's Slack DM never shows the cited facts, because the display-only context field renders only in the inbox. In the inbox the owner can edit a draft's text, so the approved message can drop facts the draft cited.
- 04d H3: the plan did not say what the digest's batch thumbs up does to its facts. The safer default was that it settles the item only.
- 04e M5 recommended the opposite: a thumbs up confirms.

05 took readings 2 and 5. 04d H3's reading won over 04e M5, since a batch confirm would lock in facts the owner scrolled past.

## Decision

Cited or listed facts become confirmed when the owner:

- approves a draft through Ontic's sign-off object, which lists the cited facts and reads "Approve and confirm N facts";
- approves the card in mcpd's inbox with the draft unchanged;
- gives a thumbs up on an agent's report, which confirms the facts that report lists.

Facts stay unreviewed when the owner:

- approves a draft in the Slack DM, which never shows the facts. The message sends, and the receipt says the facts were left unreviewed;
- edits a draft before approving it. The message sends, and the receipt says so;
- gives a thumbs up on the backfill digest. That settles the digest item only. Its facts stay unreviewed until they confirm them one by one, a report confirms them, or a draft approval does.

The hold records where it was decided (`decided_via`: ontic, mcpd_inbox or slack) and the final text from mcpd's "(Approved)" result. One ledger change marks the hold sent, confirms the facts this rule allows, and settles the pending item with its receipt.

The project page offers `?review=unreviewed|conflict|changed|gone` and `?source=<id>` filters, linked from the digest's rows and the stats counts, so the owner can work through the backfill's facts by source.

## Consequences

- A confirmed fact always means the owner saw it.
- After the backfill, most facts stay unreviewed. Answers show their chips dashed, and drafts that cite them list them as unconfirmed until they review them.
- A refresh that replaces an unconfirmed backfill fact needs no evidence and raises no "Changed by agent" item, which keeps tripwire 3 quiet.
- Approving in the Slack DM is the fastest path and confirms nothing. They can confirm the facts in Ontic afterwards.
- D1 tests each path: the Ontic object, the inbox unchanged, the Slack DM and an edited draft.
