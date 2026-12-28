---
id: ontic.decision.one_tap_target
status: accepted
date: 2026-12-04
affects:
  - ontic.attention
  - ontic.outbox
---

# One tap per pending item, except prod-target mcpd cards, which also take the typed short name

## Context

The operator job's second target is one tap per pending item, with a typical morning of 10 items or fewer cleared from the phone in under 2 minutes. Red team 04e C2 found a conflict. mcpd makes the owner type the target's short name on every high-risk card, and on homebox 42 of 48 cards since 2026-10-22 were high risk, all from shell-mcp's prod patterns. Those cards cannot be one tap.

05 Q2 recommended keeping mcpd's rule and amending the target. Those cards come from their own debugging sessions and expire within about 29 minutes, so a morning list rarely holds one. In review (07), the owner answered yes.

## Decision

- Target 2 reads: one tap per item, except prod-target mcpd cards, which also take the short name.
- mcpd's typed-name rule for high-risk cards stays. Ontic's sign-off object asks for the short name inside the object and sends it with the decide request, and mcpd refuses a high-risk decide without it. Deny stays one tap. Amended 2026-12-28: the owner types the name only for a command on a production machine or database, and only a name of 1 to 30 letters, digits, dashes and dots. A draft takes one tap, and so does another client's card whose tool sends text (a message, reply, comment or mail), and Ontic sends mcpd the short name of the rendering they saw. mcpd had marked a Slack reply high risk and named it by its thread's number, "1764838800.000100)", which nobody types.
- Every other item settles with one primary action from its index row or its object: Approve on a normal mcpd card, Thumbs up on a report, Retry on a quota-ended turn, Mark handled on a bw or Slack row. Correct and Decide open the object, where they type or pick.
- D2's tests seed ten items of mixed kinds, settle each with one action, and check that a high-risk card asks for the name. A playwright-cli run at 390 x 844 clears them and records the time. Stage X closes with the owner's own timed pass on the phone.

## Consequences

- Prod-target cards keep their friction, and the safety rule stays in mcpd. Since 2026-12-28 Ontic answers it by itself for messages, whose whole text the owner reads before the tap.
- The target is measurable, and D2 and X gate on it.
- A morning that holds a fresh prod card adds the time it takes to type one short name.
