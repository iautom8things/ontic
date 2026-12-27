# Swarms

A swarm is the workers of one coordinator, with @handles and a board they share. Nobody knows the steps of the work yet, and the workers must talk while they do it. The decision record says why it is built this way.

The tables, the reads and the function heads exist. Starting a swarm, posting, waking and ending answer that this version cannot run a swarm yet.

```spec-meta
id: ontic.swarms
kind: module
status: draft
summary: "Ontic.Swarms keeps swarms, swarm_members, swarm_posts and swarm_mentions, unaudited like thread groups. A member is a worker by its ticket ref, or the coordinator by its thread, chat agent or worker ref, under a handle that is unique in its swarm. It has no process of its own. A swarm that nobody started costs nothing: handles/1 runs no query without refs."
surface:
  - lib/ontic/swarms.ex
  - lib/ontic/swarms/swarm.ex
  - lib/ontic/swarms/member.ex
  - lib/ontic/swarms/post.ex
  - lib/ontic/swarms/mention.ex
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
  statement: "`handles/1` answers the handle of each worker by its ref, the newest when it was in several swarms, never the coordinator's, and runs no query for an empty list. `of_coordinator/1` answers the running swarm of a thread, chat agent or worker, else its newest. `members/1` answers the coordinator first. `posts/2` answers a page oldest first, before or after a number, each with who wrote it and the members it named. A wake of the coordinator by a post that named nobody is not in that list."
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.swarms.records
    - ontic.swarms.reads
```
