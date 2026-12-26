---
id: ontic.decision.worktrees_first_class
status: accepted
date: 2026-12-10
affects:
  - ontic.worktrees
  - ontic.workers
  - ontic.runtime.session
---

# Worktrees are read from git's files, and a bound thread runs in one through its cwd

## Context

The owner works in many git worktrees at once, from terminals, workers and threads. Ontic knew a worktree only as a worker's private folder: a project showed none, a thread could not run in one, and Cmd K could not find one. Listing worktrees with `git worktree list` on every page or keystroke would fork a process per repo per read. A thread's session that carried the worktree in `sessions.worktree` would let the Gate's own-worktree rule allow an agent to force-remove a worktree the owner made.

## Decision

`Ontic.Worktrees.Inventory` reads git's own files (`<common>/HEAD`, `<common>/worktrees/*/HEAD`, `gitdir`, `locked`) with no command and no cache. Only a single project's Worktrees tab asks git for status, through a behaviour that test config stubs, and off the page process.

A thread binds to a worktree at creation only. Its sessions carry the worktree as `sessions.cwd`, never as `sessions.worktree`, so `Launch.cwd/2` and the Gate's roots honor it while the own-worktree rule stays a worker's alone. Launch, Gate, Session and `thread.open` are unchanged. One lock per worktree path keeps one live session in it across threads and workers, so two sessions never edit the same files at once.

A thread binds only to a worktree Ontic made, a worker's or one the New worktree job made. The Reaper kills every same-user orphan under a session's cwd when the session ends. The owner's main checkout and their terminal worktrees hold their own long-running processes, such as a dev BEAM or a tmux server, so a thread there would kill them. Narrowing the Reaper to orphans the session started would keep those checkouts open to threads, and is left to a Reaper change outside this stage.

A new worktree is made by an Oban job with one attempt, never on the page. Branch names are checked before any command, an existing branch is checked out without `-b`, and the new flow refuses one. Remove never forces unless the owner confirms it after git refuses.

## Changed on 2026-12-23

Ontic used to leave every worktree in place and to refuse a start whose folder was gone. Nothing asked anyone to remove one, so this repo had 95, and 78 of them were finished. Ontic now puts away a worktree nobody has used for 3 days, daily, through `wt` on a host that has it, and brings it back when its thread or worker starts again. That makes removal cheap to undo, so no record has to say whether the work was finished, and no branch is ever deleted.

Ontic asks `wt` for a worktree by its path, not by its branch. An agent can switch branches in one, and a detached one has none.

The sweep asks `wt` which worktrees are unused and puts each one away itself, under the lock a session's start takes and after the same live session check. `wt sweep --apply` alone looks for processes once and moves folders after, so a session that started in between would lose its folder, and it cannot see a session that Recovery left idle.

## Changed on 2026-12-26

The Reaper no longer matches by folder in a checkout. There it ends only processes whose environment carries the session's `ONTIC_SESSION`, and their children. The owner's own servers in the same folder keep running. On macOS a leftover that hides its environment, such as a detached /bin/sleep, stays too.

A thread could not move to another project when it had a worktree or a project's PM. The owner can now move any thread. The worktree stays where it is, and the thread stores the worktree's repo, since the new project can have another one.

## Consequences

The tab and Cmd K cost no fork, and a terminal-made worktree shows on the next read. Two threads in one worktree take turns rather than running side by side. Workers now check out an existing ticket branch instead of failing on it.