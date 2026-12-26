---
id: ontic.decision.command_routines
status: accepted
date: 2026-12-26
affects:
  - ontic.command_routines
  - ontic.schedules
  - ontic.attention
  - ontic.tools
  - ontic.web.shell
---

# Commands run detached from Ontic, and one tap approves them

## Context

A routine could only send a prompt. Many checks need no agent until something is wrong: a nightly test run, a sync, a report. Sent as a prompt, each of them costs an agent's turn to find that all is well. Kept in launchd or cron, each has its own log file, nobody sees it fail, and an agent can neither start it nor hear its end.

A command may run for hours, and Ontic restarts whenever it ships. An Oban job can't own such a run: Lifeline rescues a job after 90 minutes and would start a second copy. A process under the BEAM ends with it. The routines' own tables don't fit either. Their boot step starts every unfinished run again, and an older release after a rollback would send a script as a prompt.

The wall-clock decision said that agents get no tool for routines. They have had one since agents could propose a prompt routine, which waits for the owner's approval.

## Decision

- Command routines have two unaudited tables of their own, command_routines and command_runs. Two partial unique indexes hold the rule that a slot runs once and a routine has one open run. A run copies what it runs. Its state is read from its columns, and the words in them have no check, since SQLite can't widen one and an older release must be able to read a newer word.
- A small shell runner owns each try, in a process group of its own that Ontic starts and never links to. It keeps the time limit, the stop, the size of the log and the exit code. The state of a try is the name of one file in its folder. A rename is atomic, so the name is also the lock that lets one runner start. Ontic makes that file once per try, asks for a stop with a signal and reads what is there. A restart of Ontic changes nothing for the command.
- A run that Ontic can't account for ends as failed or interrupted, in words, and never starts again by itself. A run that could not start within two hours does not start.
- A command is `bash -e` with an empty stdin, no terminal and an environment built from nothing. The form's Test uses the same path, so what the owner tests is what runs at night.
- The exit code is the outcome, and a file named by ONTIC_RESULT is the message. Printed output is the log and wakes nobody. An agent hears new text, the start of a streak of failures and its end. The same text, or a failure that goes on, is told again after 6 days. Three scheduled runs in a row that never ran count as a failure. A result is saved first and sent after, and reaches the agent as data, never as an order.
- An agent may propose a command, read one, and start, stop or pause one the owner made or approved. Each new command waits for one approval that shows the whole script, unless the owner turned on the switch that lets an agent start routines on its own. It covers prompts and commands alike, since an agent that runs free can run any command already. This replaces "agents get no tool for them" in ontic.decision.routines_wall_clock, and the rest of that decision stands.

## Refused

- Chains, queues and a choice of what happens when runs overlap: `&&` in the script does the first, and the rest is the road to a workflow engine.
- A limit on all runs together: one stuck run would stop the others.
- Turning a routine off after some failures, or starting an interrupted run again: the first fails in silence, and a script may not be safe to repeat.
- A store for secrets, or a token that lets a script call Ontic.

## Consequences

A command outlives a release, a crash and a rollback, and an older release ignores both tables. Commands run as the owner with the owner's logins, so the approval is there for clarity and is no sandbox. After a restart of Ontic, macOS may treat a running command as another program when it reads protected folders. Under systemd a restart of the unit ends its commands, which then read as failed. Whoever moves a job out of launchd or cron has to turn it off there, or it runs twice.
