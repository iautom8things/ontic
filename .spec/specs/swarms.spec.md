# Swarms

A swarm is the workers of one coordinator, with @handles and a board they share. Nobody knows the steps of the work yet, and the workers must talk while they do it. The decision record says why it is built this way.

All members run on the coordinator's machine. A swarm whose coordinating thread moves to another machine stays behind: its wakes follow the thread, but it cannot be answered from there.

```spec-meta
id: ontic.swarms
kind: module
status: draft
summary: "Ontic.Swarms keeps swarms, swarm_members, swarm_posts and swarm_mentions, unaudited like thread groups. A member is a worker by its ticket ref, or the coordinator by its thread, chat agent or worker ref, under a handle that is unique in its swarm. Roster starts members through Ontic.Workers, Board writes a post with its mentions and jobs in one transaction, and Wakes hands a mention over through Ontic.Watches.Deliver and tells the coordinator when the swarm is quiet. A swarm has no process of its own, and one that nobody started costs nothing: handles/1 runs no query without refs, and no job follows a swarm at rest."
surface:
  - lib/ontic/swarms.ex
  - lib/ontic/swarms/swarm.ex
  - lib/ontic/swarms/member.ex
  - lib/ontic/swarms/post.ex
  - lib/ontic/swarms/mention.ex
  - lib/ontic/swarms/roster.ex
  - lib/ontic/swarms/board.ex
  - lib/ontic/swarms/shows.ex
  - lib/ontic/swarms/wakes.ex
  - lib/ontic/jobs/swarm_wake.ex
  - lib/ontic/jobs/swarm_quiet.ex
decisions:
  - ontic.decision.swarm
  - ontic.decision.test_tiers
```

```spec-requirements
- id: ontic.swarms.records
  priority: must
  statement: "A swarm has one domain and is running, finished or stopped. A handle stands once in a swarm, and so does a worker. A post has a number that is unique on its board, and is by a member, the owner or Ontic. A mention stands once for each post and member. Deleting a swarm deletes its members, posts and mentions."
- id: ontic.swarms.reads
  priority: must
  statement: "`handles/1` answers the handle of each worker by its ref, the newest when it was in several swarms, never the coordinator's, and runs no query for an empty list. `of_coordinator/1` answers the running swarm of a thread, chat agent or worker, else its newest. `members/1` answers the coordinator first. `posts/2` answers a page oldest first, before or after a number, each with who wrote it and the members it named. A wake of the coordinator by a post that named nobody is not in that list. `changes/1` answers for each author the branch and the files it changed against its base, from its worktree, and leaves out one without a change."
- id: ontic.swarms.members
  priority: must
  statement: "A conversation starts a swarm and coordinates it, one running swarm at a time. A helper starts none. `start/2` and `add/3` check every member before anything is written: a handle of small letters, digits, - and _ that is not reserved, a ticket or a brief, and work of the swarm's own domain, which no earlier yes of the owner changes. Only the coordinator adds members. Each member is a worker that `Ontic.Workers` starts without a notice to its starter, with the member's id as its start id, so a start that comes again is the same worker. A ticket that has a running worker is refused. A member that cannot start leaves the swarm and its answer holds the error. The first message of a worker in a running swarm says its handle, the others, the goal and how the board wakes. A member that joins broadcasts {:thread_changed, {:worker, ref}} on the threads topic."
- id: ontic.swarms.post
  priority: must
  statement: "Members, the coordinator and the owner post. A post has 1 to 8,000 characters. Its secrets are taken out before it is saved, and when the scanner gives no verdict the built-in patterns decide and the post lands. Handles are an argument and are never read from the text. An unknown handle, the author's own, or more than 3 for a member that does not coordinate is refused, and nothing is written. When an agent writes the newest post of the board again within 10 minutes, with the same text and names, it is the same post. An agent outside the swarm can neither read nor post. A post after the end is refused. After the commit `{:swarm_changed, id}` goes to `subscribe/1`."
- id: ontic.swarms.shows
  priority: must
  statement: "An agent's post can hold up to 4 pictures and changed files. A picture is named by an `Ontic.Attachments` id of the author's own conversation, a changed file by its path as `changes/1` lists it for the author. A name is never opened as a path. Anything else, and any name from the owner, refuses the post before it is written. The post keeps the id, name, type and size of a picture, and the path, status and line counts of a file, so reading a board opens no file. `posts/2` answers them as `shows`, and `read/3` answers kind and name. `change_lines/3` answers the changed lines of one file as the author's branch is now."
- id: ontic.swarms.wakes
  priority: must
  statement: "One transaction writes the post, a mention for each member it wakes and the `Ontic.Jobs.SwarmWake` for each, so a crash after it loses no wake. The wake has the fixed message id `swarm:<post>:<handle>`, so a second delivery starts no second turn. A post that names nobody wakes the coordinator, and one of the coordinator that names nobody wakes nobody. While a wake of the coordinator waits unread, further posts without a name join it, and it keeps the deepest round of them."
- id: ontic.swarms.rounds
  priority: must
  statement: "A mention's depth is that of the deepest mention its author read in its current turn, plus one. A turn that read none has 0. A mention deeper than 6 is written as too_deep and wakes nobody. The first time, Ontic writes a line on the board that wakes the coordinator with depth 0. The second time it writes the line and opens one item for the owner. Until the coordinator or the owner posts again, a further one adds nothing."
- id: ontic.swarms.wake_job
  priority: must
  statement: "A wake reads the swarm and the worker first, and again right before the message is handed over. When the swarm is over or the worker was stopped, the mention is skipped with the reason. A worker that is queued, being set up or without a free place is woken when it runs. A thread that is moving is tried again. A wake that fails for good, or ten times, is marked failed. The message names its author and the post, and its header has no sender, since the answer goes on the board. One by the owner says so in its header."
- id: ontic.swarms.quiet
  priority: must
  statement: "While somebody in a swarm has work, one `Ontic.Jobs.SwarmQuiet` looks every 20 seconds. The swarm is quiet when no worker starts, runs, waits for the owner, has mail or has work of its own going (`Ontic.Agents.Presence.own_work?/1`), no wake waits and the coordinator is in no turn. Ontic then writes one line on the board that wakes the coordinator and names members that broke off or could not be woken, and the job ends until the next wake or member. When every worker was stopped, nobody is told."
- id: ontic.swarms.read
  priority: must
  statement: "`read/3` answers a member with the goal, the status, each member's state and one line of at most 200 characters for each post it has not read, at most 50 at once, and moves its read mark. With a number it answers the whole text of that post. The board of a swarm that is over can still be read."
- id: ontic.swarms.end
  priority: must
  statement: "Only the coordinator and the owner finish or stop a swarm. Both first end it and take back the wakes that still wait, in one transaction. Finish keeps a summary, answers who still works or had such a wake, stops workers that still queue and lets the others end their turn. Stop then stops each worker, and a worker whose session a wake opened in the meantime is stopped again. Worktrees and branches stay after both."
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.swarms.records
    - ontic.swarms.reads
    - ontic.swarms.members
    - ontic.swarms.post
    - ontic.swarms.shows
    - ontic.swarms.wakes
    - ontic.swarms.rounds
    - ontic.swarms.wake_job
    - ontic.swarms.quiet
    - ontic.swarms.read
    - ontic.swarms.end
```
