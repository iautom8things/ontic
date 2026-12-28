---
id: ontic.decision.swarm
status: accepted
date: 2026-12-27
affects:
  - ontic.workers
  - ontic.tools
  - ontic.runtime.session
  - ontic.domains
  - ontic.visibility
---

# A swarm is workers who share a board, and a post wakes only whom it names, or its coordinator

The specs describe what runs today. Each step of this decision changes them when it lands.

## Context

An agent can already ask other agents in two ways. A helper or a council answers a question. A workflow runs steps that are known before it starts. Neither fits work where nobody knows the steps yet and the agents have to talk while they do it.

Workers can do such work, and they can write to each other. But they have no common place to read what the others found. Each message goes to one agent and starts a turn there. Two agents who always answer each other never stop.

## Decision

**A swarm is the workers of one coordinator.** It adds a list of members with @handles, a board and a view. It has no engine, no process of its own and no steps. One module, `Ontic.Swarms`, stands on top of workers and the path that wakes an agent. Ask when you need an answer. Use a workflow when you know the steps. Use a swarm when nobody knows the steps yet and the workers must talk. Workflows and council stay as they are.

**The board is in Ontic's database.** One transaction writes the post, a row for each mention and the job that wakes. A crash in between loses nothing. Posts are an exception to ontic.decision.pointers_not_copies. A post has at most 8,000 characters. It is checked for secrets on its author's machine before it is saved or sent. When the scanner is missing, the built-in check runs and the post still lands. What should outlive the swarm goes to the project's ticket board.

**A post wakes only whom it names, or else the coordinator.** A mention wakes that member and no other, under a fixed id made of the post and the handle. Handles are an argument of the tool and are never read from the text, so `@doc` in a code sample wakes nobody. An unknown handle is refused before the post is written. A post names at most 3 members. The coordinator may name all. A member that still waits for its place gets the mention with its first message. An idle member costs nothing.

A post that names nobody wakes the thread that started the swarm. A post of that thread itself then wakes nobody. While such a wake waits, further posts join it and start no second one. It counts in the rounds like a mention.

**Answers to answers stop after 6 rounds.** A mention has a depth: that of the deepest mention its author read in that turn, plus one. A turn that the owner starts has depth 0. From depth 6 on, posts land and wake nobody, and the coordinator is told once. The second time, the owner gets one line. Ontic counts depth and never volume, because a healthy swarm of 12 has many wakes.

**One swarm has one domain,** fixed at the start. An agent of the other domain can still write to one member. That stays a message and never becomes a post.

**The coordinator hears when it is quiet.** When nobody works or has mail, the coordinator is told once. What a member's own program still runs counts as work, as `Presence.own_work?` reports it today.

**Finish and stop are two things.** Finish takes a summary. It stops new wakes first and names the work that is still open. It never refuses for good. Members end their turn, and their worktrees and branches stay. Stop marks the swarm first and then stops the members. Before each wake, Ontic checks the swarm and the member again, so nobody comes back after a stop.

**Members write in worktrees of their own.** A reviewer only reads. The board shows which files each branch changed. That is information and not a lock. One member is named to merge.

**Reading is cheap.** The board gives one line for each post, and the whole text by its number.

**Members can run on linked machines.** There is one copy of the board, on the coordinator's machine. Each machine keeps a small row for its own members, so that a stop also reaches a machine that slept. Posts, wakes and stops wait until the other machine takes them, and it does not matter which side opens the connection. When the coordinator's thread moves to another machine, the board stays where it is and the coordinator leads from there.

## Decided against

- **A board kept in Git.** It cannot save a post and its wake in one step. It has no check for secrets, and a deleted post stays in its history.
- **Helpers as members.** A helper gives one answer and is done. A member stays and is woken again.
- **Thread groups as the list of members.** They only arrange what the owner sees and change nothing an agent does.
- **A mention of all for everybody.** One post would start a turn for each member, and each of them could do the same.
- **A limit by the number of wakes.** It would stop a large swarm that works well, and let two agents go on for a long time before it stops them.

## Consequences

The database keeps text that agents wrote to each other. Today a message stands there only until it is delivered. A post stays. The length limit, the check for secrets and the one domain keep that small and in its place.

A mention that comes too deep is not lost. It is on the board, and the coordinator decides whether to go on. A post that names nobody costs a turn of the coordinator, and a busy board can wake it often. Posts that come while it works join one wake.

Two members can still change the same file. The board shows it early, and the member who merges settles it.

A swarm needs no linked machine and nothing new to set up. While the coordinator's machine sleeps, the board stands still. Members elsewhere go on with their own work, and their posts wait.
