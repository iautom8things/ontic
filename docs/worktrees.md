# Worktrees

Ontic makes a git worktree for each worker and for a thread that asks for one.
It needs only git: a new worktree starts from the remote's default branch, in
`<repo>-<branch>` beside the main checkout. A thread or worker whose folder is
gone gets a new one there on its branch when it starts again.

A setup problem never stops a worker. Its first message says what went wrong.

## With a `wt` command

If a command named `wt` is on Ontic's tool path, Ontic uses it in place of git.
Any program that answers these calls, run in the repo, will do:

| Call | What Ontic expects |
| --- | --- |
| `wt new BRANCH --json` | Makes the worktree, or brings back one that was put away. |
| `wt rm PATH --json` | Puts one away with its files and keeps its branch. |
| `wt undo PATH --json` | Brings back what was put away from there, on the branch it had, or on its commit when it had none. Fails when there is nothing. |
| `wt sweep --json` | Names the clean worktrees nobody has used for 3 days, and changes nothing. |
| `wt sweep --days 0.0834 --json` | The same for 2 hours. |
| `wt sweep --days 36500 --apply --json` | Empties what `wt` itself no longer keeps. |
| `wt drop-databases --json` | Drops the test databases of worktrees that are gone, each as an object with `name` and `dropped`. Optional: a `wt` that answers with its usage is not asked for more. |

Each prints one JSON list of objects with a `path`, or `null` for none. `new`
adds `created` or `restored` when it did either, and can add `problem`, which
goes into the first message. If `new` fails and left no worktree, Ontic uses git,
and if `undo` fails, it makes a new worktree on the branch. Ontic leaves folders
in `~/.cache/wt/trash` out of a project's worktrees.

With `wt`, Ontic puts away unused worktrees every day at 04:40 local time, in
every repo it lists and in the one of each project, including worktrees you made yourself. It skips one with
changes, with a process or a live session inside, or used in the last 3 days.
A worktree goes sooner, about 2 hours after its pull request merged, if it is still at
the commit that merged, or at one the default branch has, and has no changed or untracked
file. A stopped worker's goes after 12 hours, if origin has its commits.
The branch always stays.

Every 15 minutes Ontic also empties the folders `wt` keeps put-away worktrees in,
`~/.cache/wt/trash` or `.wt-trash` beside the repo. While
the disk of a folder has less than 20% free, the builds in it go. On
Linux the oldest worktrees go after them. It stops once 20% is free. On Linux one put away over 12 hours ago goes in
any case. Ontic never empties one with changed or
untracked files, with a commit that neither origin nor a merged pull request has, with
a lock, or with a process inside. Files that git ignores there are gone. Ontic's log names
what went and how much of the disk was free before and after.

To keep a worktree for good, run
`git worktree lock PATH`. Without `wt`, Ontic puts nothing away.
