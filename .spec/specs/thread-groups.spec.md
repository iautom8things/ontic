# Thread groups: related threads under one name

On 2026-12-09 the owner sent references of a coordinator thread that opens threads on several harnesses and keeps them in one collapsible tree. Related threads across projects, chat agents and workers sat scattered across the rail's flat Needs you, Working and Quiet sections, and neither the owner nor a coordinating agent could gather them.

A thread group is a name over related threads. The owner makes one from a thread's Session info, and an agent makes one with `thread.group` (ontic.tools.thread_group). A worker an agent starts joins its starter's group by itself. The rail and /threads draw a group as one collapsible tree (ontic.web.shell.req.thread_groups, ontic.web.threads.req.thread_groups), and grouping never hides what needs the owner.

TG1 groups this machine's threads. TG2 lets a group hold threads on the owner's other machines, and TG3 lets an agent open a project thread on any harness, here or on another machine, with `thread.open` (ontic.tools.thread_open), which gathers what it opens into the caller's group. Remote helper seats (`helpers.ask` and `helpers.council` with an instance), Cmd K group search, per-row menus on /threads, model and PR badges on rows, and drag-and-drop ordering are out of scope.

```spec-meta
id: ontic.thread_groups
kind: module
status: draft
summary: "Ontic.ThreadGroups keeps thread_groups (a name and whether it is folded) and thread_group_members, each member exactly one of a chat agent's canonical chat (agent_id), a project thread (thread_id) or a worker (ticket_ref), checked by num_nonnulls = 1 with a unique partial index on each, so a thread sits in at most one group and a slug rename keeps it. index/0 reads every group and each member's row slug in one query, ordered by inserted_at. A change to a group's name or members broadcasts {:thread_changed, {:group, id}} on the threads topic; a fold broadcasts nothing. The chief of staff joins no group and a helper never gets a member row. A worker an agent starts joins its starter's group in one INSERT ... SELECT that locks the group row it reads, inside the start's transaction, so a concurrent ungroup never fails the start."
surface:
  - lib/ontic/thread_groups.ex
  - lib/ontic/thread_groups/group.ex
  - lib/ontic/thread_groups/member.ex
  - lib/ontic/thread_groups/open.ex
decisions:
  - ontic.decision.thread_groups_metadata
  - ontic.decision.test_tiers
```

```spec-requirements
- id: ontic.thread_groups.stable_members
  priority: must
  statement: "Thread ids resolve to lowercase UUIDs even when the supplied UUID has uppercase letters. A member of a thread group is a thread's stable target, never its slug: a chat agent's canonical chat by agent_id, a project thread by thread_id or a worker by ticket_ref, exactly one per row (the thread_group_members_one_target check). A unique partial index on each target column keeps a thread in at most one group, so `Ontic.ThreadGroups.put_member/2` moves a thread from any group it sat in and puts it last in its new one. A renamed agent keeps its group; deleting a project thread, an agent or the group drops the membership with it. `resolve/1` reads a row's key (an agent's slug, a project thread's id, a worker's ticket ref) and refuses the chief of staff (`{:error, :chief}`, since Home stays pinned on its own) and a helper's session id (`{:error, :helper}`, since a helper draws under its parent). `create/2` refuses the chief of staff as a member. A group's name is trimmed and holds 1 to 80 characters."
- id: ontic.thread_groups.index
  priority: must
  statement: "`Ontic.ThreadGroups.index/0` answers every group oldest first as id, name and collapsed, and `by_slug`, the group of each member by the slug its thread row carries (the agent's current slug, the project thread's id, the worker's ticket ref), in one query over thread_groups, their members and the members' agents. Every list it and `list/1` answer orders by inserted_at (ontic.platform.list_ordering). `list/1` answers each group with its members' keys, names and domains, and with `work: true` leaves out a personal member and a group whose every member is personal."
- id: ontic.thread_groups.broadcasts
  priority: must
  statement: "Creating, renaming and ungrouping a group, and putting or removing a member, broadcast {:thread_changed, {:group, id}} on the threads topic (`Ontic.Agents.Presence.topic/0`), so every open page's Shell hook reads the rows and groups again within its 200 ms window. Folding or unfolding a group (`toggle_collapsed/1`) flips it in Postgres and broadcasts nothing."
- id: ontic.thread_groups.remote_members
  priority: must
  statement: "A thread group may hold a thread on another of the owner's machines as `{:peer, machine, key}`: thread_group_members' nullable `peer` and `peer_key` columns, where the key is the stable one that machine's snapshot gives its row (`chat:<agent id>`, `thread:<thread id>` or `worker:<ticket ref>`). The one-target check takes exactly one local target with no peer pair, or no local target with both peer columns set, and a unique partial index on (peer, peer_key) keeps a remote thread in at most one group, so `put_member/2` moves it like any member. `resolve/1` reads `<machine>:<key>` as that pair without asking the machine. `index/0` answers the remote members oldest first as `remote`, `list/1` answers each as kind :remote keyed `<machine>:<key>` with no domain, and nothing in `Ontic.ThreadGroups` reads the fleet."
- id: ontic.thread_groups.auto_group
  priority: must
  statement: "Check the project boundary on the resolved destination before creating a thread, joining a group or delivering its brief. A held call creates none of them. `Ontic.ThreadGroups.gather/4` puts a thread `thread.open` just opened into its caller's group: a group named by the call (its id or its name, in any letter case) when one exists, else the group the caller's thread sits in, else a new group named by the call or after the caller, holding the caller's thread first and then the opened one. The chief of staff joins no group, so its opened threads gather under a group named after it with no lead row, found again by that name. One transaction holds `Ontic.Repo.advisory_lock!(\"thread_groups:\" <> <caller key>)` over the read and the writes, so two opens from one caller at once make exactly one group, and the change broadcasts {:thread_changed, {:group, id}} once it commits, so the opened thread slides into every open rail."
- id: ontic.thread_groups.inherit
  priority: must
  statement: "`Ontic.ThreadGroups.inherit/2` puts the worker on a ticket into the group its caller sits in: the caller's session resolves to its worker ticket, its project thread or its agent's canonical chat, and a helper session to its parent's. It runs one INSERT ... SELECT ... FOR KEY SHARE ... ON CONFLICT DO NOTHING, so a worker already in a group stays there, and a group ungrouped before or during the start adds nothing and raises nothing. A caller with no session or agent here (the owner, a remote agent) adds nothing."
```

```spec-scenarios
- id: ontic.thread_groups.scn.worker_joins_starter
  covers:
    - ontic.thread_groups.inherit
    - ontic.workers.group_inherit
  given:
    - "the Triage PM in the group Retry work, and a ticket on a configured board"
  when:
    - "the PM starts a worker on the ticket over /mcp"
  then:
    - "the worker's membership is in Retry work, written before its session started, and the rail's index maps its ticket ref to the group"
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.thread_groups.stable_members
    - ontic.thread_groups.index
    - ontic.thread_groups.broadcasts
    - ontic.thread_groups.inherit
    - ontic.thread_groups.remote_members
    - ontic.thread_groups.auto_group
```
