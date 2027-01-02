# Worktrees: git worktrees across projects, threads, workers and search

The owner works in git worktrees all day, from terminals, from workers and now from threads. Before DEV2, Ontic knew a worktree only as a worker's private folder: a project showed none of them, a thread could not run in one, and Cmd K could not find one. DEV2 makes them first-class without a fork per keystroke, without loosening the Gate and without holding a page while git runs.

The inventory reads git's own files, so listing a repo's worktrees forks nothing and a worktree made in a terminal shows on the next read. Only a single project's Worktrees tab asks git for status, once per load, off the page process. A thread made from that tab is bound to one worktree for life, and only to a worktree Ontic made. A worktree nobody has used for 3 days is put away, and comes back when its thread or worker starts again. Its sessions run there through the session's cwd, never through `sessions.worktree`, so the Gate counts the folder among the session's roots while an agent in the thread still cannot force-remove it. A new worktree is made by an Oban job, so the page shows Setting up and moves on.

Out of scope: worktree arguments on `thread.open` (workers make agent-spawned worktrees), PR watches made on bind, a cache of the inventory, and moving a bound thread to another worktree.

```spec-meta
id: ontic.worktrees
kind: module
status: draft
summary: "Ontic.Worktrees.Inventory lists a repo's primary and linked worktrees from <common>/HEAD and <common>/worktrees/*/{HEAD,gitdir,locked} with no fork and no cache, and for_project/1 joins each with its project's bound threads, its domain's workers, their active PR watches and whether a session runs there. Ontic.Worktrees.Status reads git status only for the Worktrees tab, stubbed in test. Ontic.Worktrees.ensure/3 refuses branch names a shell or git could misread, slugs / in folder names, checks out an existing branch without -b; remove/2 puts a worktree away with wt rm, or git worktree remove without wt, refuses the primary checkout, and refuses a worktree any live session holds unless the owner ends that session with it. Ontic.Jobs.WorktreeSweep puts away worktrees unused for 3 days, finished ones 2 hours after their PR merged and a stopped worker's after 12 hours, and bring_back/3 undoes it at the next start. A thread bound with Ontic.Threads.create_in_worktree/4, the main checkout included, runs its sessions with the worktree as cwd, gets a folder that is gone back before it starts, and keeps it when it moves to another project; Ontic.Jobs.WorktreeCreate makes a new one off the page. One live session per worktree across threads and workers. The project's ?tab=worktrees, WorktreeComponents.badge/1 and Cmd K's worktree matches show them."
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
  - lib/ontic/worktrees/trash.ex
  - lib/ontic/worktrees/status/stub.ex
  - lib/ontic/jobs/worktree_create.ex
  - lib/ontic/jobs/worktree_sweep.ex
  - lib/ontic/previews.ex
  - lib/ontic/previews/systemd.ex
  - lib/ontic/previews/door.ex
  - lib/ontic/previews/pipe.ex
  - lib/ontic_web/live/hooks/preview.ex
  - lib/ontic_web/live/preview_live.ex
  - lib/ontic_web/live/thread_live/remote_preview.ex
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
  statement: "`Ontic.Worktrees.Inventory.list/1` answers a repo's worktrees from git's files alone, with no command and no cache: the primary checkout from `<common>/HEAD`, then each linked worktree from `<common>/worktrees/<name>/HEAD`, `gitdir` and `locked`, each as its path, folder name, branch, short sha when detached (`branch: nil`), and whether it is the primary checkout and locked. A bare repo lists no primary checkout, a registration whose folder is gone or in `wt`'s trash is left out, and a worktree made in a terminal shows on the next call."
- id: ontic.worktrees.domain_isolation
  priority: must
  statement: "`Ontic.Worktrees.Inventory.repo/1` takes a project's repo from its catalog entry, or else from its working folder when that is a git checkout, and only when `Ontic.Repos.Domain` gives a project of that domain the repo (ontic.domains.req.repo_domain); otherwise the project has no repo and `for_project/1` answers `{:error, :no_repo}`. `for_project/1` lists only the project's own open threads and the workers of the project's domain (or of none), so a worker from the other domain never shows under a project's worktree."
- id: ontic.worktrees.status
  priority: must
  statement: "Only a single project's Worktrees tab reads the status of several worktrees, through the `Ontic.Worktrees.Status` behaviour: the real `read/1` runs `git status --porcelain=v1 --branch` with a 5 second limit and answers `:unknown` on a failure, `read_all/1` reads at most 8 side by side, and `OnticWeb.ProjectLive.Worktrees` loads both the worktree inventory (`:wt_inventory`) and status (`:wt_status`) in `start_async/3` so git never holds the page. Test config puts `Ontic.Worktrees.Status.Stub` in its place, which forks nothing and answers what a test set with `Ontic.TestEnv.put/2`. `parse/1` counts each changed path and reads ahead, behind and the upstream from the `##` line."
- id: ontic.worktrees.branch_names
  priority: must
  statement: "`Ontic.Worktrees.ensure/3` refuses a branch name outside `valid_branch?/1` before any command runs: a letter or digit first, then letters, digits and `. _ / -`, at most 100 characters, with no `..`, `@{` or `//` and no `.lock`, `/` or `.` at the end. So no shell or git reads a name as more than a name. The git fallback's folder is the repo's folder name, a dash and the branch with each `/` as `-` (`folder/2`), so `feat/x` never nests a parent folder."
- id: ontic.worktrees.existing_branch
  priority: must
  statement: "A branch that exists (a loose ref or a packed-refs line, read from disk) with no worktree is checked out as it is, by `wt new` or `git worktree add <path> <branch>` with no `-b`. A branch only `origin` has is checked out the same way, and git makes the local one. With `new: true`, `ensure/3` refuses a name whose folder another branch holds."
- id: ontic.worktrees.start_branch
  priority: must
  statement: "Code that another machine pushed is found. Before a branch that is not here is made, origin is fetched and pruned for at most 10 seconds: always for the git fallback, and with `wt`, which looks at its default branch only, when a branch was named or a linked machine is in peers.json. A branch deleted there is gone here too. Without a linked machine and a name, `wt new` runs as before and nothing is added. A branch that origin has right after that fetch begins there (`wt new <branch> --from origin/<branch>`). `ensure_detailed/3` takes `:from`, the branch a new one begins at, on origin first and else here. A name that neither has makes nothing and says so. A worktree or a branch that is there already is never reset: when it lacks commits of the named branch, when that branch is gone, or when the fetch failed, `setup_log` says it, so the worker's first message does too."
- id: ontic.worktrees.safe_remove
  priority: must
  statement: "`Ontic.Worktrees.remove/2` runs `wt rm <path>` in the repo's primary checkout, which keeps every file for 14 days. Without `wt` it runs `git worktree remove` and lets git refuse a tree with changes, answering git's last line in words. `force: true`, the owner's confirmed Remove and lose its changes, runs `git worktree remove --force`. It refuses the primary checkout and a worktree in which any session still live in the record runs (a thread's cwd or a worker's worktree), and never deletes the branch. `end_sessions: true`, the owner's End session and remove, first ends those sessions as ended_by_owner and waits up to 15 seconds for each. One that does not stop keeps its worktree. A worker whose worktree it removed gets `worktree_removed_at`."
- id: ontic.worktrees.thread_binding
  priority: must
  statement: "`Ontic.Threads.create_in_worktree/4` opens a project thread bound to one worktree of its project's repo: an existing path from the inventory, the main checkout and a worktree made in a terminal included, is bound ready at once. `{:new, branch}` binds ready to the checkout that has the branch, or else pending after the branch passes `valid_branch?/1` and is not being set up for another of the project's threads. Ending such a thread's session leaves the owner's own programs in that folder running, since the Reaper matches a checkout's processes by their environment alone. A thread binds only at creation. When `attach_project/3` moves it to another project it keeps the worktree, and `threads.worktree_repo` then names the worktree's repo. `update/3` never changes a thread's project. `thread.open` takes no worktree."
- id: ontic.worktrees.async_create
  priority: must
  statement: "A new worktree is made by `Ontic.Jobs.WorktreeCreate`, inserted in the same transaction as its pending thread, with one attempt, unique on repo and branch while it waits or runs, and a 12 minute timeout over the setup's own 10. It runs `ensure_detailed/3` with `new: true`, on the branch as it is when it exists. A setup problem leaves the thread ready and goes into its first message (ontic.workers.setup_never_blocks). Then `Ontic.Threads.worktree_made/2` marks the thread ready with the path or failed with those words and broadcasts `{:thread_worktree, id, state}` on `Ontic.Threads.worktree_topic/1`. No page waits on it and none uses `start_async/3` for it."
- id: ontic.worktrees.bound_launch
  priority: must
  statement: "A bound thread's session runs with its worktree as `sessions.cwd` and never in `sessions.worktree`, so `Launch.cwd/2` honors it, the Gate counts it among the session's roots, and the Gate's own-worktree rule never lets an agent force-remove it. `Runtime.start_session/2` passes `worktree: path` in the context block's options. A start refuses a pending thread (`{:error, :worktree_pending}`) and a failed one (`{:error, :worktree_failed}`). When the folder is gone, `Ontic.Worktrees.bring_back/3` puts it back at the same path before the launch, for a thread and for a worker. `wt undo <path>` brings back the one put away from there, with its files, on the branch it was on then or on its commit when it had none. When that finds nothing, or there is no `wt`, it makes a new worktree on the thread's or worker's branch. A folder that cannot come back, a detached one with nothing put away among them, or that is no checkout of the worktree's repo (`Threads.repo/1`), refuses the start (`{:error, :worktree_gone}`), except for a worker that resumes its conversation, which goes on in an empty folder at that path (ontic.workers.over_by_owner), and a thread never falls back to another cwd."
- id: ontic.worktrees.put_away
  priority: must
  statement: "`Ontic.Jobs.WorktreeSweep` runs daily at 04:40 host local time and puts away the worktrees nobody has used for 3 days in each repo `Ontic.Repos.list/0` holds, after `Ontic.Repos.Catalog.ensure_loaded/1` has loaded that list, and in the one at the `workdir` of each project that is not archived, since the scan behind that list goes through no symlink and looks only in the folders the host names. A repo that both name counts once. `wt sweep --json` names them: clean, not locked, beside the primary checkout, with no process inside and no commit or checkout for 3 days. Ontic then runs `wt rm <path>` on each one under the lock a session's start holds on that path, and only where no session is live in the record, so a session that started after `wt` looked, or that Recovery left idle with no process, keeps its folder. A last `wt sweep --days 36500 --apply` empties what `wt` itself no longer keeps. The branch always stays, no record changes, and the next start of the thread or worker brings the worktree back. Without `wt` the job runs nothing."
- id: ontic.worktrees.put_away_finished
  priority: must
  statement: "`Ontic.Jobs.WorktreeSweep` with `only: merged` runs every 30 minutes and puts away the worktrees of finished work in each repo of ontic.worktrees.put_away that has a linked one. `wt sweep --days 0.0834 --json` names the candidates: clean, not locked, beside the primary checkout, with no process inside and no commit or checkout for 2 hours. Then, under the lock a session's start holds on that path, no session may be live in the record and git may list no changed or untracked file, also when its config hides untracked ones, and one of two things must hold. Its pull request merged over 2 hours ago, whoever made the worktree: a merged PR watch (`Ontic.PrWatcher.Watch`) ends on its commit, or is of its branch and the remote's default branch has the commit. A commit of the default branch alone says nothing, since a new worktree is at one too. Or it is the worktree of a worker that was stopped over 12 hours ago, and a branch on origin or a merged pull request has its commit. The `_build`, `node_modules` and `assets/node_modules` of a merged one are deleted first, only what git ignores of them. When something fails or cannot be read, the worktree stays for the daily sweep. A worktree a thread is bound to is never part of this. It asks GitHub nothing, writes one log line for each worktree it puts away and changes no record. The branch stays, and the next start brings the worktree back."
- id: ontic.worktrees.trash
  priority: must
  statement: "`Ontic.Jobs.WorktreeSweep` with `only: trash` runs every 15 minutes and keeps the folders small in which `wt` keeps put-away worktrees (`Ontic.Worktrees.Trash`), in each repo of ontic.worktrees.put_away. On Linux a worktree put away over 12 hours ago goes. While less than 20 percent of a trash folder's disk is free, `_build`, `node_modules` and `assets/node_modules` go first, only what git ignores of them, and then, on Linux, whole worktrees, the oldest first. `df` is read again before each one, and it stops once the disk has that room. What the folder holds sets no limit, since copies of a build can share their blocks, which `du` counts in each copy. On macOS no whole worktree goes (`config :ontic, Ontic.Worktrees.Trash, whole:`), since an ignored file of the owner's, such as .env, could not come back. Only a worktree that holds nothing but what is somewhere else too is touched: git lists no changed or untracked file, a branch on origin has its commit or a pull request that merged ended on it, it is not locked, and no process works inside. Any other stays as it is, and so does all when the processes cannot be read. Git takes it away without force, under the lock on the folder it came from, so none goes while a start brings it back. The builds of every folder go before a whole worktree of any. No branch goes, and one line in Ontic's own log says how many went and names up to 40 of them, with the free space of the disk before and after. After whole worktrees went, `wt drop-databases --json` runs once in each repo they were of and drops the test databases of worktrees that repo has no more. `wt` alone decides which those are. On macOS it does not run, an older `wt` without the command changes nothing, and a failure is one line in the log."
- id: ontic.worktrees.one_live_session
  priority: must
  statement: "At most one session runs in a worktree at a time across threads and workers. A start in a worktree, a bound thread's or a worker's, takes a lock on the path and answers `{:error, :worktree_busy}` while a session of another thread or worker is still live in the record there (its cwd or worktree), so two sessions never edit the same files at once. A thread's or worker's own live row does not count against it."
- id: ontic.worktrees.project_tab
  priority: must
  statement: "The project page has a Worktrees tab at `?tab=worktrees` listing the primary checkout and each linked worktree with its branch or short sha, its folder relative to the primary checkout's parent, Main checkout, Detached and Locked when they apply, what changed and how far it is ahead or behind, the threads and workers in it and their PRs. New thread here, on every row, opens a thread the owner made (`by: :owner`), bound to that worktree, and lands in it. New worktree takes a branch, lands in a thread at once when a checkout has it, shows the refusal in words inside the form, and shows Setting up until the job's broadcast, or the failure with Ask Operator. Remove worktree acts only on a worktree the tab listed, reads End session and remove while a session runs there, and when git keeps the tree shows git's words with Remove and lose its changes as the one irreversible call. A project with no git repo in its domain reads why through `Controls.empty_state/1` (#worktrees-no-repo), with no box."
- id: ontic.worktrees.preview
  priority: must
  statement: "A thread or worker whose linked worktree has an executable `bin/preview` shows Open preview when the browser came in at a loopback address and the host runs systemd. It opens `/chat/:slug/preview` in a new tab, which starts the app (`Ontic.Previews.start/1`), shows Starting with the app's last lines, and goes to `http://preview-<slot>.localhost:<4860 + slot>` once it answers. The host name is the slot's own, so a preview never sees or replaces Ontic's session cookie. A start that failed shows those lines and starts again only on Retry. One worktree has at most one preview and six run at a time. A seventh start names the one idle longest, and Stop it and start this one replaces it (`Ontic.Previews.replace/2`). A preview with an open connection counts as in use, and among the others the one whose log is oldest goes first. Stop preview ends it, as putting its worktree away does. It ends by itself after 3 hours with no connection, and after a day. systemd holds the state, so a restart of Ontic ends none and nothing is stored."
- id: ontic.worktrees.preview_apart
  priority: must
  statement: "`Ontic.Previews.Systemd` runs `bin/preview` with its own empty network, an empty home and `/run`, a clean environment and no new privileges. It sees the system's files, the language tools and the repo's git folder read only, and may write only its worktree, without the worktree's `.git`, which says what git config Ontic reads there. The slot's loopback port is the one way in. When the host cannot give it a network of its own, the preview refuses to start."
- id: ontic.worktrees.linked_preview
  priority: must
  statement: "The page of a linked machine's thread has Stop preview in More while the preview of its branch starts or runs. That machine says how the preview stands (off, starting, ready or failed) with the numbers of the thread's header, asked again with each heartbeat and at once when one starts or stops. Stop is the act stop_preview (`OnticWeb.ThreadLive.RemotePreview`). It answers before the app has ended, and the button goes when the stream says so. A link that serves one domain hears of no preview in a folder it may not read (`OnticWeb.Peer.Scope.folder?/2`) and stops none there. A project that is only shared shows none, and neither does an older Ontic."
- id: ontic.worktrees.linked_preview_open
  priority: must
  statement: "Open preview on the page of a linked machine's thread shows the app of its branch in the browser of this machine, only where the owner reaches Ontic as localhost. `/instances/:instance/chat/:slug/preview` asks that machine to start the preview (the acts start_preview and look_preview), and then opens a door (`Ontic.Previews.Door`): a free port of this machine's loopback under a random `preview-<random>.localhost` name, never Ontic's own address. Each connection whose first request carries that name goes through the link's own channel as one WebSocket (`Ontic.Previews.Pipe`, `OnticWeb.Peer.PreviewSocket`) to the preview's port there, and no machine opens a port to the network. A door carries 32 connections, and the next waits. It shuts two minutes after the last one, or when that machine says the preview or thread is gone. A request that opens a WebSocket gets the host and origin the app knows. That machine checks the link and the thread's domain and folder at the start, every 15 seconds, and at once when the owner changes a link there (ontic.access.req.linked_socket). When the link drops the open connections close and the door stays. A project that is only shared shows no Open, and an older Ontic is named as one to update. The stream of a machine that only connects to this one carries no WebSocket, so the page says that Open preview does not work from here yet and starts nothing."
- id: ontic.worktrees.badge
  priority: must
  statement: "`OnticWeb.WorktreeComponents.badge/1` draws a worktree's branch or folder name in mono after the branch glyph, on existing tokens only, wrapping rather than scrolling on the phone; Cmd K's thread and worker results and the Worktrees tab use it."
- id: ontic.worktrees.search
  priority: must
  statement: "Cmd K (`Ontic.Search.search/2`) matches a project thread on its worktree branch and a worker on its worktree's folder name, from their rows in Postgres and never from disk. The palette shows the branch's badge on those rows, never a folder name: a thread's `worktree_branch`, and a worker's ticket ref, the branch `Ontic.Workers` makes, while its worktree is there, its title is not the ref already and it did not end a day ago or more."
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
    - "the worktree is back at /tmp/r/repo-feat-x on feat/x and the session runs in it; when git refuses to make it, the start answers worktree_gone and writes no session row"
- id: ontic.worktrees.scenario.detached_thread_wakes
  covers:
    - ontic.worktrees.bound_launch
  given:
    - "under gates-host, the real wt, and a thread bound to a worktree on a commit that no branch holds"
  when:
    - "the worktree is put away and the thread's session starts again"
  then:
    - "the worktree is back at its path on that commit and the session runs in it"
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
    - ontic.worktrees.start_branch
    - ontic.worktrees.safe_remove
    - ontic.worktrees.thread_binding
    - ontic.worktrees.async_create
    - ontic.worktrees.bound_launch
    - ontic.worktrees.put_away
    - ontic.worktrees.put_away_finished
    - ontic.worktrees.trash
    - ontic.worktrees.one_live_session
    - ontic.worktrees.project_tab
    - ontic.worktrees.preview
    - ontic.worktrees.preview_apart
    - ontic.worktrees.linked_preview
    - ontic.worktrees.linked_preview_open
    - ontic.worktrees.badge
    - ontic.worktrees.search
```