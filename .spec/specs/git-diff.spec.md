# Git diff: what changed in a thread's worktree

A thread bound to a worktree, or a worker in one, does its work in git. Before DEV3 the owner had to leave Ontic for a terminal to see what it changed. DEV3 adds a Diff drawer to the thread header that reads git only when they open it, lists the changed files first and opens one file's lines on a tap. A tap on a line or a hunk puts it in the composer as a diff line chip, so they can comment on the exact lines.

Git runs in Ontic's own process here, outside the Gate, on folders an agent writes. So every git call is hardened against what a repo can make git do: take index.lock from a live agent's commit, run an fsmonitor hook, an external diff, a textconv or a content filter from the repo's config, read a branch name as a flag, read a pathspec as magic, or read past what memory should hold. A path that may hold secrets is never diffed, an untracked file is read only when it is a regular file inside the worktree, and every hunk and excerpt passes the secret screen before it reaches the page or the composer.

Out of scope: staging, committing, reverting or any write to the worktree; `git fetch`; diffs of a worktree no thread or worker runs in; syntax colors inside a diff.

```spec-meta
id: ontic.git_diff
kind: module
status: draft
summary: "Ontic.Worktrees.Diff reads a worktree's changes on demand in two scopes, uncommitted (git status --porcelain=v1 -z and git diff --numstat -z HEAD) and branch (git diff --merge-base against origin/HEAD's branch as last fetched, read from disk), behind a behaviour stubbed in test. Every git call passes --no-optional-locks, -c core.fsmonitor=false, an empty command for each content filter the repo names, and on diff --no-ext-diff --no-textconv --no-color --submodule=short, with revisions after --end-of-options and paths under --literal-pathspecs, and runs through Ontic.Worktrees.run/6 with a 5 second limit and a 512 KiB stdout cap that stops the process group. The list checks git's top level is the worktree, holds secret paths on both sides of a rename, untracked links and files outside the worktree, binary and non-UTF-8 files, and starts with 80 files. A file's hunks start at 1,500 lines and pass Ontic.Secrets. OnticWeb.DiffDrawer mounts only for a ready bound thread or a local worker with its worktree, is one button until opened, opens a drawer (wide view on the desk) or a full phone screen with start_async, and turns a picked line or hunk into a server-built, screened :diff_line chip through chip-add. The diff-add and diff-del washes and inks are their own Look tokens."
surface:
  - lib/ontic/worktrees/diff.ex
  - lib/ontic/worktrees/diff/stub.ex
  - lib/ontic_web/live/diff_drawer.ex
  - lib/ontic_web/components/diff_components.ex
decisions:
  - ontic.decision.git_diff_in_process
  - ontic.decision.test_tiers
```

```spec-requirements
- id: ontic.git_diff.on_demand
  priority: must
  statement: "`OnticWeb.DiffDrawer.available?/2` is true for a thread bound to a worktree whose `worktree_state` is ready, a worker thread whose local worker has a worktree and no `worktree_removed_at`, or any thread whose local working directory sits inside a git repository; Home and threads outside a git checkout mount no drawer. Closed, the drawer is one Diff button in the thread header and, on the phone, where the header has no room, Diff sits in the thread's More, two taps from the diff, and Session info repeats no way there; closed, it stays under 1 KB of HTML. It runs no git and reads no diff until the owner opens it. Open, it reads the list in `start_async/3`, so git never holds the page, and supports Uncommitted, Branch vs base, and Latest turn scopes, unified or split side-by-side view, Expand/Collapse all with `IntersectionObserver` lazy hunk loading, Hide whitespace, and Open in editor via `Ontic.Host.Editors`."
- id: ontic.git_diff.git_safety
  priority: must
  statement: "Every git call `Ontic.Worktrees.Diff` makes passes `-c diff.autoRefreshIndex=false` and the options of `Ontic.Git.Inert`: `--no-optional-locks`, `-c core.hooksPath=/dev/null` and no signature check. So the index file is never written and a file that was only touched is no change. What the own config of the repo, of its worktree or of a submodule sets is off: the file monitor, each content filter with an empty clean and process command, and each merge driver with one that fails (refusing the read when a name could not be passed that way). One that the config of the user or the system sets runs, also where the repo's own config gives the same key the same text, so the files of Git LFS are no change. The filter of Git LFS is off where the repo sets an extension of it. Git fetches no missing object. On diff it passes `--no-ext-diff --no-textconv --no-color --submodule=short`; status passes `--ignore-submodules=all`. Revisions follow `--end-of-options`, a file's paths follow `--` under `--literal-pathspecs`, and the base branch passes `Ontic.Worktrees.valid_branch?/1` before it reaches git. A list first checks that `git rev-parse --show-toplevel` is the worktree's own folder and refuses a folder inside another checkout. `Ontic.Worktrees.Status`, `Ontic.Threads.Place` and the look of `Ontic.Fleet.Copies.Commits` read with the same options. Tests put `Ontic.Worktrees.Diff.Stub` in place, so only the diff's boundary test forks git."
- id: ontic.git_diff.byte_cap
  priority: must
  statement: "`Ontic.Worktrees.run/6` with `max_bytes:` keeps all of stdout up to that many bytes, and at the byte past it stops the command's process group and answers an error with `capped: true` and the stdout read so far. The diff reads every git call with a 512 KiB cap and a 5 second limit: a capped list keeps the whole entries before the cap and says more files changed than it shows, and a capped file reads Too large to show here."
- id: ontic.git_diff.scopes
  priority: must
  statement: "The drawer compares in two scopes and never fetches. Uncommitted lists `git status --porcelain=v1 -z --untracked-files=all` with each file's counts from `git diff --numstat -z HEAD`, and opens a file with `git diff HEAD -- <path>`, or the untracked file's own lines. Branch vs <base> reads the base from `refs/remotes/origin/HEAD` on disk (origin/main when it is missing or odd), labels it as last fetched, and lists and opens files with `git diff --merge-base <base> HEAD`."
- id: ontic.git_diff.secret_safety
  priority: must
  statement: "A file whose path, or whose old path in a rename or copy, `Ontic.Tools.Thread.secret?/1` matches once joined to the worktree reads Hidden (may hold secrets), with no counts and no diff. An untracked file opens only when `lstat` says it is a regular file and its real path stays inside the worktree, read with a bound; a link reads Link, not opened. A file git counts as binary, or whose bytes are not UTF-8 text, reads Binary file and is never decoded. A file's hunks pass `Ontic.Secrets.screen/2` and show redacted before they reach the page; a screen with no verdict keeps them hidden."
- id: ontic.git_diff.drawer
  priority: must
  statement: "The shell places the sheet and its scrim outside the scrolling page and sticky header. Open, the drawer is a sheet from the right on the desk with a Full screen toggle. It is a tab of Logs (ontic.web.threads.req.panel_tabs) and stands where Logs stands, in the same size, so beside the text it covers nothing of the thread and the owner can write while it is open. In full screen it fills the window but for 12 px on each side, with no tabs. Opening the Diff closes the tab of Logs that was open, and the Diff waits under a tab opened later with what is open in it. On the phone it is a sheet that fills the screen. Its header holds the Uncommitted and Branch vs <base> choice and Refresh. Over the list stands its total, the number of files with their added and removed lines, or the first 80 of how many when more changed. It lists files first, by path with the numbers in it read as numbers (step_2 before step_10), each with its name over its folder, its status word unless it is a plain edit whose counts or hold already show it, and its added and removed counts or why it is held. A rename shows only what changed, old then new. The list first holds 80 files, with Load more files for the next 80. Loading more files keeps the open file and its loaded lines while it remains available. A tap opens one file's lines, loaded then and the only lines in the assigns, initially 1,500 with Load more lines for the next 1,500. Expanded reads retain the byte and time limits and screen every displayed line again. Each line shows its old and new numbers and a + or - beside the diff washes. A failure shows its words with Retry and Ask Operator. A move to another thread closes the drawer, so nothing read for one thread shows on the next."
- id: ontic.git_diff.comment_chip
  priority: must
  statement: "A tap on a line, or on a hunk's header for the whole hunk, picks it, and a second tap in the same hunk takes the span. Each pick builds its chip in `start_async/3`, never in render, and Add to message pushes `chip-add` with a `:diff_line` chip to the thread: the path, the first and last line numbers on the new side (the old side when every picked line was removed), the HEAD sha, and a body the server builds from the screened lines it showed and screens again (`Ontic.Worktrees.Diff.excerpt/3`). A screen with no verdict shows its words with Retry and Ask Operator, and no chip."
- id: ontic.git_diff.look
  priority: must
  statement: "Added and removed lines draw on their own Look tokens, diff-add and diff-del washes with diff-add-ink and diff-del-ink signs and counts, never on live or stuck. `Ontic.Look.Pairs` holds ink, graphite and each ink on its wash over canvas and the inks on canvas and raised at 4.5:1, and each ink 0.06 in OKLab from live-ink and stuck-ink; a migration inserts the four tokens into a store made before them."
- id: ontic.git_diff.budget
  priority: must
  statement: "Opening the drawer on a bound thread stays within an action budget: no SQL, and bounded diff bytes and assigns for a list of changed files."
```

```spec-scenarios
- id: ontic.git_diff.scenario.hostile_repo
  covers:
    - ontic.git_diff.git_safety
    - ontic.git_diff.secret_safety
  given:
    - "a worktree whose .git/config sets an fsmonitor hook, a textconv, an external diff and a clean filter that each write a marker file, an untracked link to a key outside the worktree, a changed .env and a token in a changed file"
  when:
    - "the owner opens the diff drawer and a changed file"
  then:
    - "no marker file appears, the index is not rewritten, the link reads Link, not opened, .env reads Hidden (may hold secrets), and the token reads [redacted]"
- id: ontic.git_diff.scenario.comment_in_composer
  covers:
    - ontic.git_diff.comment_chip
  given:
    - "a thread bound to a ready worktree with a changed lib/a.ex"
  when:
    - "the owner opens the drawer, opens lib/a.ex, taps two lines of one hunk and taps Add to message"
  then:
    - "the composer holds one diff line chip for lib/a.ex at those lines, whose body is the server's screened lines"
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.git_diff.on_demand
    - ontic.git_diff.git_safety
    - ontic.git_diff.byte_cap
    - ontic.git_diff.scopes
    - ontic.git_diff.secret_safety
    - ontic.git_diff.drawer
    - ontic.git_diff.comment_chip
    - ontic.git_diff.look
    - ontic.git_diff.budget
```
