---
id: ontic.decision.drafts_in_ontic
status: accepted
date: 2026-12-04
affects:
  - ontic.outbox
  - ontic.attention
  - ontic.runtime.floor
---

# Ontic keeps drafts as durable holds; mcpd runs and audits every outbound write, decided by hold key over a bearer loopback API Ontic polls

## Context

mcpd's `Approvals.gated/3` blocks the calling tool until a human decides, and a Slack or Jira card expires after about 30 minutes; 15 of 48 cards on homebox expired. Its inbox answers only on loopback with a cookie minted through `open(1)`, and no API lets another app list or decide cards. Drafts must wait hours for the owner, and the chief of staff must approve mcpd items from the phone. Architecture 03 §6.2 chose both: a durable hold in Ontic plus an mcpd change, with HMAC-signed requests, an SSE event stream and decide by card id.

The red team trimmed and fixed that change.

- 04c B3: HMAC signing and a replay cache defend against someone watching loopback traffic, which is outside the threat model of cooperative, fallible agents. A bearer from a mode-600 key file gives the same protection there. The digest binding is the part that matters.
- 04c D7: a server-side poll of the card list finds cards from other clients within seconds, so the SSE stream can wait.
- 04a T7: mcpd caps pending cards at 5 per principal, and Ontic is one principal.
- 04a T14: Ontic cannot compute mcpd's digest without copying its plugins' rendering, and a fresh card's id arrives only after the call that creates it.
- 04a T15: a crash between mcpd's write and its result could send twice on restart, and every deploy would resubmit every live card.
- 04a T13: the Slack DM path differs from the inbox (ontic.decision.fact_confirmation).

05 reading 1 lets the owner sign off on Ontic's page as well as in mcpd. Stage D1 names this record as its ADR, and stage M builds the mcpd side.

## Decision

- `outbox.draft` and `outbox.withdraw` screen the text, write a hold of kind draft and a Sign-off pending item, and answer the agent at once: "Drafted as h-31. It waits for the owner's sign-off." The turn never blocks, and the hold never expires.
- `Ontic.Holds.Sender` submits each draft to mcpd as client `ontic` with a `_meta.ontic` block (item URL, hold ref, agent, cited facts with the unconfirmed count). It keeps at most 4 live cards and queues the rest by age (`card_state: queued`). It maps mcpd's refusals (draining, cap, duplicate) to states and copy, and stores the final text from mcpd's "(Approved)" result in the hold.
- mcpd runs and audits every outbound write. Only mcpd runs a gated write. Its 30-minute deadline and its high-risk short name stay as they are. Amended 2026-12-28 (ontic.decision.one_tap_target): Ontic sends a draft's short name by itself.
- mcpd's loopback API for Ontic: `GET /ontic/cards` returns pending cards with mcpd's own rendering of target, body and editor values, and the digest. `POST /ontic/cards/decide` takes a hold ref or card id, the decision, the digest, the actor and, for high-risk cards, the typed short name. A decide for a card that does not exist yet waits briefly for it. Auth is a bearer derived from ~/.config/mcpd/ontic.key, compared in constant time. There is no HMAC, replay cache or SSE. The audit line records "decided via ontic, session <id>".
- `Ontic.Mcpd.Poller` reads `GET /ontic/cards` every 5 seconds and broadcasts changes on `attention`. Every poll is a full resync.
- The sign-off object renders mcpd's card fields from the poll and sends that digest with the hold key.
- At boot, before anything else, Ontic reconciles every hold whose card was live with mcpd's recorded outcome and settles the ones that were sent. Ontic never resubmits on its own. An expired or withdrawn card is resubmitted only when the owner taps Approve, then decided at once.
- A tool or ask hold unanswered for 2 minutes, or raised while no page is connected, gets a `relay.ask` card, oldest first, within the card budget. `relay.ask` has no side effect.
- mcpd's Slack policy makes the `jira` and `relay` mounts one-tap at normal risk. Stage M amends mcpd's Slack one-tap ADR and reopens `ui_cookie_from_open_nonce` for the API. Approving the plan approved those mcpd ADR changes.
- Golden requests, responses and digest examples live under mcpd's test/fixtures/ontic_api/, and Ontic pins them by hash.
- The owner can decide in three places: Ontic's page, mcpd's inbox and the Slack DM.

## Consequences

- A draft can wait days without loss, and the chief of staff view is the durable list.
- One-tap approval in the Slack DM works only while the card lives, about 29 minutes. After that, one tap on Ontic's page resubmits and decides.
- A deploy or an mcpd restart repeats no DM and loses no card, and a write that ran before a crash is not sent again.
- A card raised by another client shows on the page up to 5 seconds late.
- Ontic proves it decided the card it rendered from mcpd's own fields. It never computes mcpd's digest.
- warden guards ontic.key. Loopback traffic has no replay protection, which the threat model accepts.
- If stage M slips, drafts still work through mcpd's inbox and the DM, and the phone loses one-tap approval of mcpd-only items until it lands.
- Whether an approval confirms the draft's cited facts depends on where the owner approved (ontic.decision.fact_confirmation).
