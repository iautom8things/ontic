# Worktrees: git worktrees across projects, threads, workers and search

The owner works in git worktrees all day, from terminals, from workers and now from threads. Before DEV2, Ontic knew a worktree only as a worker's private folder: a project showed none of them, a thread could not run in one, and Cmd K could not find one. DEV2 makes them first-class without a fork per keystroke, without loosening the Gate and without holding a page while git runs.

The inventory reads git's own files, so listing a repo's worktrees forks nothing and a worktree made in a terminal shows on the next read. Only a single project's Worktrees tab asks git for status, once per load, off the page process. A thread made from that tab is bound to one worktree for life, and only to a worktree Ontic made, because a session's end reaps orphans by its cwd and the owner's main checkout or terminal worktrees hold their own long-running processes. Its sessions run there through the session's cwd, never through `sessions.worktree`, so the Gate counts the folder among the session's roots while an agent in the thread still cannot force-remove it. A new worktree is made by an Oban job, so the page shows Setting up and moves on.

Out of scope: worktree arguments on `thread.open` (workers make agent-spawned worktrees), PR watches made on bind, a cache of the inventory, and moving a bound thread to another worktree.

```spec-meta
id: ontic.worktrees
kind: module
status: draft
summary: "Ontic.Worktrees.Inventory lists a repo's primary and linked worktrees from <common>/HEAD and <common>/worktrees/*/{HEAD,gitdir,locked} with no fork and no cache, and for_project/1 joins each with its project's bound threads, its domain's workers, their active PR watches and whether a session runs there. Ontic.Worktrees.Status reads git status only for the Worktrees tab, stubbed in test. Ontic.Worktrees.ensure/3 refuses branch names a shell or git could misread, slugs / in folder names, checks out an existing branch without -b and refuses one in the new flow; remove/2 runs a non-force git worktree remove and refuses the primary checkout and a worktree any live session holds. A thread bound with Ontic.Threads.create_in_worktree/4, only to a worktree Ontic made, runs its sessions with the worktree as cwd, refuses to start when the folder is gone, and never moves project; Ontic.Jobs.WorktreeCreate makes a new one off the page. One live session per worktree across threads and workers. The project's ?tab=worktrees, WorktreeComponents.badge/1 and Cmd K's worktree matches show them."
surface:
  - lib/ontic/bw/identity.ex
  - lib/ontic/bw/ticket_key.ex
  - lib/ontic/bw/bridge_mapping.ex
  - lib/ontic/bw/bridge.ex
  - lib/ontic/bw/bridge/github_issues.ex
  - lib/ontic/bw/bridge/http.ex
  - lib/ontic/bw/bridge/intent.ex
  - lib/ontic/bw/bridge/linear.ex
  - lib/ontic/bw/bridge/link.ex
  - lib/ontic/bw/bridge/poller.ex
  - lib/ontic/worktrees/inventory.ex
  - lib/ontic/worktrees/status.ex
  - lib/ontic/worktrees/status/stub.ex
  - lib/ontic/jobs/worktree_create.ex
  - lib/ontic_web/components/worktree_components.ex
  - lib/ontic_web/live/project_live/worktrees.ex
decisions:
  - ontic.decision.worktrees_first_class
  - ontic.decision.test_tiers
```

```spec-requirements
- id: ontic.worktrees.bridge
  priority: must
  statement: "Poll GitHub Issues and Linear outside board operations. Import each issue once per board and tracker scope. Bind links to the configured domain. Refuse conflicting domains on paths sharing a board identity. Restore surviving mappings without restoring approval, including GitHub IDs qualified by repository. Serialize unlink and obsolete intent cleanup on the same link. Treat unrecognized GraphQL errors on HTTP 400 as permanent rejections. Disable exports for a permanently rejected issue and continue the page after row races. End the poll on credential loss, rate limits or repeated cursors. Accept only validated HTTPS tracker destinations and absolute board paths. Screen titles before storage and export. An upgrade or rollback preserves existing tracker mappings. Only owner-approved links may export titles. Record each intent before writing, look up uncertain outcomes before retry, suppress echoes and preserve conflicting edits. Unlink locally without deleting remote issues."
- id: ontic.worktrees.board_identity
  priority: must
  statement: "Worker cards skip the board registry lookup when no card has a board and a ticket key. Before creating a worktree, resolve a bare ticket to exactly one visible board or ask for its configured path. Linked checkouts and subdirectories of the same repository share a board UUID. Board identity includes the Git common directory’s device and inode and the roots of its Beadwork history. Replacing a repository at the same path gives it a new UUID. Peer keys include the sorted Beadwork history roots, so unrelated histories at the same path have different keys. A queued start, automatic promotion or retry validates symlink-free Git metadata (including primary and linked commondir pointers) and local Beadwork refs, refusing a missing, unlisted, changed or unsafe board before checkout. A legacy ticket without a key still requires a listed board with symlink-free Git metadata and a Beadwork branch. A loose branch must contain a 40- or 64-digit hexadecimal object ID. Even a legacy claim requires a regular HEAD file and readable Beadwork history. Empty, malformed or dangling refs stop both Start now and automatic promotion before checkout. The instance, board UUID and ticket id identify one worker handle across queue, retries, artifact threads and bridge mappings. Citations carry that identity even without a registry. Provisioning refuses divergent board histories without moving the local branch."
- id: ontic.worktrees.inventory
  priority: must
  statement: "`Ontic.Worktrees.Inventory.list/1` answers a repo's worktrees from git's files alone, with no command and no cache: the primary checkout from `<common>/HEAD`, then each linked worktree from `<common>/worktrees/<name>/HEAD`, `gitdir` and `locked`, each as its path, folder name, branch, short sha when detached (`branch: nil`), and whether it is the primary checkout and locked. A bare repo lists no primary checkout, a registration whose folder is gone is left out, and a worktree made in a terminal shows on the next call."
- id: ontic.worktrees.domain_isolation
  priority: must
  statement: "`Ontic.Worktrees.Inventory.repo/1` takes a project's repo from its catalog entry, or else from its working folder when that is a git checkout, and only when the repo's domain under `Ontic.Repos.Domain` is the project's; otherwise the project has no repo and `for_project/1` answers `{:error, :no_repo}`. `for_project/1` lists only the project's own open threads and the workers of the project's domain (or of none), so a worker from the other domain never shows under a project's worktree."
- id: ontic.worktrees.status
  priority: must
  statement: "Only a single project's Worktrees tab reads worktree status, through the `Ontic.Worktrees.Status` behaviour: the real `read/1` runs `git status --porcelain=v1 --branch` with a 5 second limit and answers `:unknown` on a failure, `read_all/1` reads at most 8 side by side, and `OnticWeb.ProjectLive.Worktrees` loads both the worktree inventory (`:wt_inventory`) and status (`:wt_status`) in `start_async/3` so git never holds the page. Test config puts `Ontic.Worktrees.Status.Stub` in its place, which forks nothing and answers what a test set with `Ontic.TestEnv.put/2`. `parse/1` counts each changed path and reads ahead, behind and the upstream from the `##` line."
- id: ontic.worktrees.branch_names
  priority: must
  statement: "`Ontic.Worktrees.ensure/3` refuses a branch name outside `valid_branch?/1` before any command runs: a letter or digit first, then letters, digits and `. _ / -`, at most 100 characters, with no `..`, `@{` or `//` and no `.lock`, `/` or `.` at the end. So `make worktree-new BRANCH=...` never expands `$(shell ...)` and git never reads a name as a flag. The git fallback's folder is the repo's folder name, a dash and the branch with each `/` as `-` (`folder/2`), so `feat/x` never nests a parent folder."
- id: ontic.worktrees.existing_branch
  priority: must
  statement: "A branch that exists (a loose ref or a packed-refs line, read from disk) with no worktree is checked out as it is, `git worktree add <path> <branch>` with no `-b`, and a failed checkout removes only its worktree, never the branch. With `new: true`, `ensure/3` refuses an existing branch with words that say to pick another name, so the New worktree flow never takes over or deletes the owner's commits."
- id: ontic.worktrees.safe_remove
  priority: must
  statement: "`Ontic.Worktrees.remove/2` runs `git worktree remove` in the repo's primary checkout and lets git refuse a tree with changes, answering git's last line in words; `force: true`, the owner's confirmed Remove and lose its changes, passes `--force`. It refuses the primary checkout and a worktree in which any session still live in the record runs (a thread's cwd or a worker's worktree), and never deletes the branch. A worker whose worktree it removed gets `worktree_removed_at`."
- id: ontic.worktrees.thread_binding
  priority: must
  statement: "`Ontic.Threads.create_in_worktree/4` opens a project thread bound to one worktree of its project's repo: an existing path from the inventory that Ontic made (ontic.worktrees.ontic_made) is bound ready at once, and `{:new, branch, stack?}` is bound pending after the branch passes `valid_branch?/1`, does not exist and is not being set up for another of the project's threads. A thread binds only at creation; `attach_project/3` refuses a bound thread with `{:error, :worktree_bound}` and `update/3` never changes a thread's project. `thread.open` takes no worktree."
- id: ontic.worktrees.ontic_made
  priority: must
  statement: "Only a worktree Ontic made takes a bound thread: `Ontic.Worktrees.ontic_made/1` answers the paths that a worker's row names as its worktree, not yet removed, or that any thread, archived or not, is bound to. `create_in_worktree/4` refuses any other path, the main checkout and a worktree made in a terminal included, with words that point to New worktree, and the Worktrees tab offers New thread here only on rows Ontic made, with one line saying why. The Reaper kills a session's orphans by cwd at its end, so a thread in the owner's own checkout would kill their long-running processes there."
- id: ontic.worktrees.async_create
  priority: must
  statement: "A new worktree is made by `Ontic.Jobs.WorktreeCreate`, inserted in the same transaction as its pending thread, with one attempt, unique on repo and branch while it waits or runs, and a 12 minute timeout over the setup's own 10. It runs `ensure/3` with `new: true`, whose failure reads under the branch's name with no setup named and the worktree said once (\"Ontic could not make this worktree and removed the branch. Setup failed with “...”.\"), then `Ontic.Threads.worktree_made/2` marks the thread ready with the path or failed with those words and broadcasts `{:thread_worktree, id, state}` on `Ontic.Threads.worktree_topic/1`. No page waits on it and none uses `start_async/3` for it."
- id: ontic.worktrees.bound_launch
  priority: must
  statement: "A bound thread's session runs with its worktree as `sessions.cwd` and never in `sessions.worktree`, so `Launch.cwd/2` honors it, the Gate counts it among the session's roots, and the Gate's own-worktree rule never lets an agent force-remove it. `Runtime.start_session/2` passes `worktree: path` in the context block's options. Before the launch, and before it makes any folder, a start refuses a pending thread (`{:error, :worktree_pending}`), a failed one (`{:error, :worktree_failed}`), and one whose folder is gone or is no longer a checkout of its project's repo (`{:error, :worktree_gone}`); it never makes the folder again and never falls back to another cwd."
- id: ontic.worktrees.one_live_session
  priority: must
  statement: "At most one session runs in a worktree at a time across threads and workers. A start in a worktree, a bound thread's or a worker's, takes a lock on the path and answers `{:error, :worktree_busy}` while a session of another thread or worker is still live in the record there (its cwd or worktree), so the Reaper's cwd scan never kills a sibling's orphans. A thread's or worker's own live row does not count against it."
- id: ontic.worktrees.project_tab
  priority: must
  statement: "The project page has a Worktrees tab at `?tab=worktrees` listing the primary checkout and each linked worktree with its branch or short sha, its folder relative to the primary checkout's parent, Main checkout, Detached and Locked when they apply, what changed and how far it is ahead or behind, the threads and workers in it and their PRs. New thread here, on a worktree Ontic made, opens a thread the owner made (`by: :owner`), bound to that worktree, and lands in it. New worktree takes a branch and, in a repo that vendors the worktree module, whether to start its stack, shows the refusal in words inside the form, and shows Setting up until the job's broadcast, or the failure with Diagnose. Remove worktree acts only on a worktree the tab listed, is disabled with a reason while a session runs there, and when git keeps the tree shows git's words with Remove and lose its changes as the one irreversible call. A project with no git repo in its domain reads why through `Controls.empty_state/1` (#worktrees-no-repo), with no box."
- id: ontic.worktrees.badge
  priority: must
  statement: "`OnticWeb.WorktreeComponents.badge/1` draws a worktree's branch or folder name in mono after the branch glyph, on existing tokens only, wrapping rather than scrolling on the phone; Cmd K's thread and worker results and the Worktrees tab use it."
- id: ontic.worktrees.search
  priority: must
  statement: "Cmd K (`Ontic.Search.search/2`) matches a project thread on its worktree branch and a worker on its worktree's folder name, from their rows in Postgres and never from disk. The palette shows the branch's badge on those rows, never a folder name: a thread's `worktree_branch`, and a worker's ticket ref, the branch `Ontic.Workers` makes, while its worktree is there and its title is not the ref already."
```

```spec-scenarios
- id: ontic.worktrees.scenario.terminal_worktree_shows
  covers:
    - ontic.worktrees.inventory
  given:
    - "a repo with a primary checkout on main, a linked worktree on feat/x that is locked, and a detached one"
  when:
    - "the owner adds another worktree from a terminal and the inventory is read again"
  then:
    - "the list holds main first, then the detached one with its short sha, feat/x locked, and the new one, read without a command"
- id: ontic.worktrees.scenario.bound_thread_gone
  covers:
    - ontic.worktrees.bound_launch
  given:
    - "a thread bound to the worktree /tmp/r/repo-feat-x of its project's repo"
  when:
    - "the folder is deleted and the owner sends the thread a message"
  then:
    - "the start answers worktree_gone, writes no session row and makes no folder"
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.worktrees.bridge
    - ontic.worktrees.board_identity
    - ontic.worktrees.inventory
    - ontic.worktrees.domain_isolation
    - ontic.worktrees.status
    - ontic.worktrees.branch_names
    - ontic.worktrees.existing_branch
    - ontic.worktrees.safe_remove
    - ontic.worktrees.thread_binding
    - ontic.worktrees.ontic_made
    - ontic.worktrees.async_create
    - ontic.worktrees.bound_launch
    - ontic.worktrees.one_live_session
    - ontic.worktrees.project_tab
    - ontic.worktrees.badge
    - ontic.worktrees.search
```
