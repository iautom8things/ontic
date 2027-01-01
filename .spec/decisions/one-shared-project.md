---
id: ontic.decision.one_shared_project
status: accepted
date: 2026-12-28
affects:
  - ontic.access
  - ontic.domains
  - ontic.tools
  - ontic.workers
  - ontic.web.threads
---

# The owner may open one personal project to a work machine

## Context

A link can serve one domain. A machine that is only for work then sees nothing personal, not even that it exists. That is right for nearly everything.

But one personal project can be about work on both machines. Its lead is on one of them, and agents and workers on the other need it. Before this decision the owner could open the project to messages, and still not see it from the work machine. So the owner could not send a message there to the lead.

Messages alone turned out to be too little for a personal project whose work is public, such as an open source one. Its owner works on it from both machines. On the work machine they could read a thread and answer it. They could not start one, see a ticket or follow a worker.

## Decision

- **One switch for each project.** It is off by default, only the owner sets it, and it is read on the machine that has the project. It opens the project to reading and writing, not only to messages.
- **Nothing is relabelled.** The project stays personal and the link stays for work only. The rows carry their own domain and a mark that says they are shared.
- **One function decides.** The snapshot, the routes, the streams, the lists and the messages ask the same question, and the answer is no unless the owner opened the project.
- **A thing of two projects takes the stricter one.** A thread that came from a closed project, or whose agent leads one, stays closed.
- **The database remembers the way.** In the statement that changes the project of a thread, an agent or a worker, a trigger writes the one it leaves to `former_projects`. So no writer can forget it, and the list only grows. It notes a lead that a project loses too, since that agent's own chat was about the project.
- **What came from elsewhere stays closed.** Of a conversation from another machine or from the disk nothing here tells which project it was in.
- **Ontic's general agent is of no project.** Any project can be led by a thread of it, so leading a closed one closes nothing else. Each of its threads is judged by its own projects, and its own chat stays closed.
- **The page goes over by name.** The fields and events of an opened thread stand in a list. What somebody adds later stays on its machine until it is listed.
- **Its questions go along.** What its threads ask the owner can be seen and answered on the other machine, since the thread there would say that it waits and nobody could answer. The list, the count and the answer follow one rule.
- **A link says how much.** Since 2026-12-31 each link has one of three levels for the projects that the owner opened. The owner sets it in the link's sheet, on the machine that has the projects, for each link by itself. No route and no agent sets it. The switch of a project stays one switch.
  - `messages` is to read and write in its threads. A link starts with it.
  - `files` adds the changed files and the council rooms.
  - `full` lets the owner and their agents work on the project from the other machine. It is meant for a project whose work is public. Ontic cannot tell whether it is, so the sheet says it.
- **Full opens the daily work of the project.** A new thread, the page of the project, its tickets, its workers, its facts, and all of a thread's page with Activity and Lineage work as they do for a project of the link's own domain. An agent there opens a thread with `thread.open` and starts a worker, as far as the link lets agents start work here.
- **The work runs here, on the logins that the link serves.** A thread or a worker that the other machine starts takes a login of the link's domain, and the page there offers no other. A login of the other domain is not named. With `full` the owner says yes to such a login for these projects, so no agent has to ask for it again.
- **An agent needs no second key.** Its key for the link's own domain is enough for an opened project at `full`. For every other project of the other domain it gets the answer that it gets for one that does not exist.
- **Artifacts go along at full.** Since 2027-01-01. The tab was missing on the other machine and nothing said why. The list, one artifact and its picture open there, in the thread and in the library. An artifact that a closed project made too stays on its machine, by its key too. Below `full` the tab says that the artifacts stay there.
- **Facts have one home for each machine.** Where the other machine has the project too, the fact sync keeps both the same. Where it does not, it reads and changes the facts here, and keeps no copy.
- **Closed projects stay invisible, at every level.** A level counts only for projects whose switch is on. No list, count, search, fact, ticket or refusal tells the other machine that a closed one exists. A ticket board or a folder that also belongs to a closed project stays closed.
- **What a level does not name stays closed.** At `messages` and `files` that is starting and ending, tickets, facts, settings, artifacts and the files of agents, and the other machine draws no button for them. At `full` it is what reaches past the project: moving a thread into or out of it, its switch for linked machines, its rule for crossing domains, the memory of other projects, and the machine.
- **The owner's own files go along.** The owner asked for it on the day of this decision. A picture or file they attach to a message in such a thread is part of what they wrote, so it can be opened on both machines.
- **What an agent shows the owner goes along.** Since 2026-12-31. The owner could not decide on a card whose pictures said that they stay on the other machine. So the pictures, pages, charts and files of a question, and those an agent showed in the thread, open wherever that question or thread can be read, at `messages` too. Which card or thread carries a file decides, never its id alone. A file that an agent only read or wrote stays closed, and so do paths and folders.
- **Who manages a whole machine is a flag of its own.** Since 2026-12-31 the entry of a link says whether the owner manages this machine from the other one: its settings, programs, logins, updates and commands. These belong to no project, so sharing a project never opens them. The owner sets the flag on the machine that is managed. A row in the database neither gives nor takes it. Machines that were linked before keep what they could do, since the first start with the flag writes it for each of them. The flag shows nothing of the other domain: over a link for one, its logins stay unnamed and the lists that mix both stay closed.

## Decided against

- **Allowing personal on the link.** It would open every personal project at once.
- **Marking the project as work.** Its repository, logins and memory would change sides with it.
- **The project on each turn.** A message can wait with no turn, and run as one of the next project.
- **A new session for each move.** It would change what everybody sees, and a waiting message would still go along.
- **Full for every link by itself.** Activity holds more than what people and agents said, so the owner picks the level for each link.
- **Working out from the data who may manage a machine.** It was so at first. A machine that held only work lost its remote settings with its first personal project, and nobody saw that as a setting.
- **Hiding on the reading machine.** What reaches a machine can be read there, so the sending machine leaves it out.

## Consequences

The words in the project's threads can be read on the work machine, also where they speak of another project. No code can tell. The switch says so.

At `full` Activity shows more than messages do. It holds what an agent read and what its commands printed, and an agent may have read something of a closed project. Ontic keeps the rows, names and counts of a closed project back, but it cannot filter that text. The sheet says so beside the level.

A thread that was filed under a closed project by mistake stays closed on such a link, also when nothing was said there. A new thread in the opened project is the way out.

Moves from before this decision left no trace of their own. Only a session that ran in the closed project tells of one. The owner looks at the threads of a project once before turning the switch on.

Every new route, act or list for a linked machine is closed for such a project until somebody opens it by name.
