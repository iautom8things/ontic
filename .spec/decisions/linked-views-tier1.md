---
id: ontic.decision.linked_views_tier1
status: accepted
date: 2026-12-31
affects:
  - ontic.access
  - ontic.platform
  - ontic.web.shell
  - ontic.web.project
  - ontic.studio
  - ontic.backfill
---

# Daily views of linked machines are built in, and setup pages are never built a second time

The daily views below run today, and each machine sends its number. The rest of this decision is not built yet. The specs describe what runs today, and each step changes them when it lands.

## Context

The owner works on several machines and wants to use all of them from the one in front of them. So far each page that should work for another machine was built a second time. That takes four layers: a route on the other machine, a rule for which link may use it, a module here that asks and reads the answer, and a page here that draws it.

For a page that is open all day this is worth it. Threads of all machines stand in one list there. For a page that somebody opens once a month it is not. Each new field has to go through all four layers, and the copy falls behind the original.

Each machine also tells the others what it can do. Its snapshot has about 90 capabilities by now, and most of them are a yes or no.

## Decision

**Tier 1 is what the owner and the agents use every day.** These views show all linked machines together, in Ontic's own pages, and stay that way:

- Home
- the rail
- threads
- workers
- pull requests
- quick tickets
- search
- the tools of agents

**Tier 2 is the setup of one machine.** Nobody needs these pages side by side for two machines. They are never built a second time, in any of the four layers, and this is for good:

- Settings
- Studio
- Backfill
- GitHub accounts
- the board mirror
- the forms that sign in a command line login

**A link for the whole machine reaches Tier 2 through one embed.** The embed shows the page that runs on the other machine, through the tunnel of the link, so a new field there needs no work here. A decision of its own says how it works and which links get it.

**One number says how new an Ontic is.** `protocol_version` is an integer that only goes up. A change that another machine has to know about raises it by one. The reader compares it with the version that a feature needs. It replaces the capabilities that only say what a release can do. What a link may do and how a machine is set up, such as its logins, are not versions. They stay fields of their own.

## Decided against

- **Building every page a second time.** Each of them costs four layers now and again with every change.
- **Moving the daily views into the embed too.** It shows one machine at a time. Home, the rail and search are useful because they show all of them.
- **One capability for each feature.** The list only grows, and nobody can test all its combinations.

## Consequences

Any other link has no setup pages of the other machine. The owner opens them on that machine.

The embed needs the other machine to be awake. A daily view can still show the last state it knew.

The copies of setup pages that exist today get no new fields or actions. This record removes none of them.

While machines update one by one, one without a number is read by its old capabilities. They can go when every linked machine sends the number.
