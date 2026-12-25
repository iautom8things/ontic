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

The rail and /threads draw one list. It opens on the Inbox: Needs you, Running and Recent, holding chats and workers from every machine. Older, idle, settled and snoozed rows wait behind counted folds, and All brings the whole list back by day. A strip above the list shows each machine's load and counts, and a tap on one filters the list. Keep threads in place stays as a choice, off by default. The Worker fleet pane, its split handle and its saved height are gone.

## Consequences

A stuck worker shows beside a stuck chat, so nothing hides in a pane that is too short. A burst of workers lengthens Running, which folds. An owner who picked Keep threads in place keeps it, since their cookie says so. A saved pane height stays unread in the browser.
