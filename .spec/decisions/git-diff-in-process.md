---
id: ontic.decision.git_diff_in_process
status: accepted
date: 2026-12-10
affects:
  - ontic.git_diff
  - ontic.worktrees
---

# The diff drawer runs git in Ontic's process, on demand, with every way a repo can run code switched off

## Context

The owner wants to see and comment on what a worktree-bound thread or a worker changed without leaving Ontic. Git must run somewhere to show that. The worktree is a folder an agent writes, so its `.git/config` and attributes are agent-writable: through `core.fsmonitor`, an external diff, a textconv or a content filter they can make git run any command, and Ontic's own process runs git outside the Gate that holds an agent's commands. A plain `git status` also takes index.lock and can break a live agent's commit, and a huge generated file can print more than memory should hold.

## Decision

Git runs in Ontic's process only when the owner opens the drawer or a thread's workbench, in `start_async/3`, never on mount and never on Home. Every call goes through `Ontic.Worktrees.run/6` with a 5 second limit and a 512 KiB stdout cap that stops the process group at the byte past it. Every call passes `--no-optional-locks`, `-c diff.autoRefreshIndex=false` (`git diff` writes the index in spite of the first) and `-c core.fsmonitor=false`, gives each content filter the repo names an empty command (and refuses the read when a filter's name could not be passed that way), and every diff passes `--no-ext-diff --no-textconv --no-color --submodule=short`. Revisions follow `--end-of-options`, paths follow `--` under `--literal-pathspecs`, and the base branch is read from disk and must pass `Ontic.Worktrees.valid_branch?/1`. A list first checks git's top level is the worktree itself. Nothing fetches.

What git prints is treated as agent-written: secret paths on either side of a rename are never diffed, untracked files open only as regular files inside the worktree, binary and non-UTF-8 bytes are never decoded, and hunks and chip excerpts pass `Ontic.Secrets` before they reach the page or the composer. The excerpt a chip carries is built on the server from the lines it showed.

A behaviour with a stub in test config keeps every other test from forking git; one boundary test runs real git against a repo whose config tries each of those commands.

## Consequences

The drawer costs nothing until it opens, and opening it never runs a command a repo's config names. A repo that relies on a content filter (Git LFS) shows its pointer files' diffs, not the smudged content. Branch vs base compares with the base as last fetched, so it can be stale until the owner fetches.
