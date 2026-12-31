---
id: ontic.decision.event_subscriptions
status: accepted
date: 2026-12-29
affects:
  - ontic.events
---

# An agent subscribes to events of a service, and Ontic reads each source once

The specs describe what runs today. Each step of this decision changes them when it lands.

## Context

An agent can wait for a time, a pull request or another agent. It cannot wait for a message in a channel, a new error or a change of an issue. Today it looks again and again, and each look is a turn that mostly finds nothing.

## Decision

**Ontic reads, the agent sleeps.** A source is one login of one service. One read serves everybody who subscribes to it. The adapter of a service only reads.

**With no subscription nothing runs.** One job follows a source while somebody wants it, and the last one who leaves takes it away.

**The start is silent.** What a new subscription's first read finds is its baseline and wakes nobody. This compares no clocks, neither Ontic's nor the service's.

**Once is held by the database.** An event has a key, and a match stands once for its subscription and event. Pages may overlap, and a read may be cut and run again.

**The cursor belongs to the adapter.** It is one map on the source, saved in one transaction with what the page brought, and only by the read that started from it. A service with many places to follow keeps them inside that map.

**Ontic is no copy of the service.** An event that nobody wanted leaves its key and its time. One that matched keeps a short text with its secrets taken out, for a week.

**A subscription runs until somebody ends it,** or until a time it was given on purpose, as for a day after a deploy. It also ends when its place is gone. Then the reason stays, so that the end can be explained. When its place moved to the other domain it is paused with that reason, since a thread can move back.

**A change keeps the subscription and starts it silent.** Its id, its history and its place stay. A new filter is a new wish, so nothing that waited under the old one is told.

**A pause forgets.** A paused subscription begins again as a new one does, silently. What happened meanwhile wakes nobody.

**One message waits for each subscription.** Whatever comes joins it until it goes out. A morning after a night of sleep is one turn, not one for each thread. A loud source is told once an hour, and nobody has to hold it.

**What others wrote is data.** It arrives under Ontic's header, on marked lines, and is never the owner's word. An author who may be from outside brings facts and a link, so nobody can write to an agent through a public channel. The owner can let the text through for one login. The switch is off at first and stands on the machine of the agents, since that one writes their messages.

**mcpd holds the logins.** An adapter asks mcpd for one listed read at a time, so Ontic sees no token of a service and starts no sign-in. A login that needs one says so where the subscription stands.

**A Sentry issue comes without its title.** A title can hold what a visitor typed. The kind, project, short id, time and link are enough to look. The switch for outside text brings it, as a marked line.

**Slack is read channel by channel.** It has no list of all news. A subscription names its channels, and a message says when its last reply came, so no thread needs a cursor of its own. Direct messages are heard only by a watch the owner made. It names one, or follows all while the owner has that switch on. The 10 that spoke last are read each minute and the others in turns, since asking 200 conversations each minute would run into Slack's limit.

**A subscription moves with its thread.** It is made anew on the other machine and takes its id for the link along. The machine with the login sees that the new one goes on from the old one, so no minute is silent. Both hear for a few seconds, because an event told twice is better than one missed.

**An agent does not hear its own posts.** Agents write to Slack with the owner's login, so their posts would wake them in a circle. Slack's apps mark what a person types there, and a post through mcpd has no such mark. So what the owner types wakes an agent. When the mark is missing nobody wakes, because a circle is worse than one message not heard.

**The place's machine asks, the one with the login answers.** So one side alone decides what wakes, and a link that only one side can open is enough. The other machine learns an id, kinds and places. It never learns who listens or which words they look for.

**The text waits with the event.** A place looks for words, so it needs the text once. Asking the service again for each event would cost a second request, and an event that is gone there by then would be lost. So a copy with its secrets taken out waits until the other machine has it, 14 days at most.

**Work may wake a personal place, when the owner says so.** Both are the owner's, and some want one agent for all of it. So it takes the owner, a warning and a machine that serves both. An agent cannot do it, since a public channel could then talk one into it. Personal never wakes work.

**One machine keeps a login, and asks for each read.** Two machines can have the same login, so that one reads while the other sleeps. Then somebody has to say who reads. A lease that runs out would need clocks, terms and a laptop that knows it slept. Here the machine that keeps the login asks and saves, and the one with the login only answers. A laptop that wakes for a minute has nothing to go on with, and an answer that comes too late reaches nobody. The price is that nothing is read while the machine that keeps it is off, so the owner picks one that is always on.

**A watched project gets states, not events.** An event is told once, and a machine that slept would get each of them. For a project only how each issue stands now counts, so a newer state takes the place of the one that waits. The first one is the line between old and new issues and is never replaced, else an issue that comes while the other machine sleeps would count as old.

**PR watches stay as they are.** They have their own table and their own way to wake.

## Decided against

- **An end date by default.** A subscription that ends by itself is a surprise.
- **Patterns in filters.** A word is found or it is not, and nobody has to test an expression.
- **A table of cursors for each channel or thread.** Only the adapter knows what its places are.
- **A message for each thread or issue.** A read finds them together, so they would start several turns at the same moment.

## Consequences

What happens between the wish and the end of the first read is not heard. That is at most one read, which starts at once.

A read every minute is as fast as it gets. A push from the service can come later and would use the same keys.
