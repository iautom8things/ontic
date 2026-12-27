---
id: ontic.decision.inbox_first_rail
status: accepted
date: 2026-12-25
affects:
  - ontic.web.shell
  - ontic.web.threads
retires:
  - ontic.web.shell.req.fleet_split
---

# The rail is one inbox, with no pane for workers

## Context

The rail listed every thread by day and kept workers in a second pane under a drag handle. The owner had to read two lists to learn what needs them, and a few live threads sat among dozens nobody had touched for a week. Agents run on several machines, and nothing showed which one was busy.

## Decision

The rail and /threads draw one list. It opens on the Inbox: Needs you and Recent, holding chats and workers from every machine as one tree. A thread stands under the one that opened it, and a green count on its row says how much works below it. There is no Running section, since a thread that starts or stops work would move between sections all day. Recent goes by when the owner last wrote, so agents at work move nothing. Older, idle, settled and snoozed rows wait behind counted folds, and All brings the whole list back by day. A strip above the list shows each machine's load and counts, and a tap on one filters the list. Keep threads in place stays as a choice, off by default. The Worker fleet pane, its split handle and its saved height are gone.

## Consequences

A stuck worker shows beside a stuck chat, so nothing hides in a pane that is too short. What needs the owner is lifted out of its tree into Needs you and says which row it came from. A burst of workers only raises a count, since trees start folded. A thread an agent started never stands alone while the row that opened it shows. An owner who picked Keep threads in place keeps it, since their cookie says so. A saved pane height stays unread in the browser.
