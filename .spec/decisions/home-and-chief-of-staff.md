---
id: ontic.decision.home_and_chief_of_staff
status: accepted
date: 2026-12-27
affects:
  - ontic.web.shell
  - ontic.web.threads
  - ontic.attention
  - ontic.thread_groups
  - ontic.agents
---

# Home is a page of its own, and the chief of staff is a chat

## Context

Home and the chief of staff's chat were one page at /. What waits on the owner sat above a long conversation, and the page had to hold the reader's place in both. The Home row in the rail wore the chief's icon and stood for two things: everything that waits, and one agent's replies. So the chief could not be settled, snoozed, marked unread or grouped like other chats, since that would have hidden Home. Many places in the code turned the chief's address into /. The chief's instructions were also a few lines, and did not say how its job differs from a project lead's.

## Decision

Home stays at / and holds two parts: Waiting on you and Your agents. It has no messages and no composer. The Home row wears a house icon and counts everything that waits on the owner. On every kind of host, / is Home.

The chief of staff is a chat agent at /chat/chief-of-staff, and the rail and /threads treat its row like any other chat agent's. It stands in Needs you while it has a question, a hold or an unread reply, and in Recent while it works or was used lately. Threads it opened stand under it while its row shows. The owner can settle, snooze, group and mark it unread, and Home stays where it is.

Home links to the chief with Ask Chief of staff, also while its chat is settled or snoozed. Search, New thread, the Agents page and Send to another agent reach it too. The owner can archive the chief. Home then hides the link and offers Restore. A host without a chief shows neither.

The chief coordinates all projects and runs Ontic for the owner. It stands above the project leads:

- It briefs the owner across projects and machines, and says which facts it relies on.
- It sends work to the lead of the project and keeps track of what crosses projects.
- It looks after projects, agents, routines and the look.
- It starts no project work itself. It doesn't hold the workers, board or pull request tools, so it never competes with a lead. It can still ask helpers for a second opinion.
- It never puts personal facts where a work project can read them. Its instructions carry this rule, and Ontic does not check the text.

An upgrade gives a chief the new instructions only when every saved version still has a text that Ontic wrote. If the owner or an agent changed the instructions, they stay.

This replaces "the chief's thread at / starts on mount" in ontic.decision.friction_floor and "the chief of staff view is the durable list" in ontic.decision.drafts_in_ontic. Drafts that wait are listed on Home.

## Consequences

Home opens without loading a conversation. Writing to the chief takes one more tap from there. Opening Home no longer marks the chief's replies as read, so they count as unread until the owner opens its chat. An old link or bookmark to / opens Home, not the chat. The owner and the page stay on one connection when they move between Home and a chat. Tests measure the size of Home and of the chief's chat separately.
