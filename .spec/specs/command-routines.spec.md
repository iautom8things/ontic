# Command routines

Some checks need no agent until something is wrong. A command routine is a script, an optional time and an optional agent. Ontic runs the script on its own, in a clean environment the owner can see, keeps the log and says in words what happened. It wakes an agent only when the script has something to say, when it starts to fail and when it works again.

A shell runner owns the running command, so a release or a crash of Ontic in the middle of a run changes nothing. The database keeps one run per slot and one run at a time. Every run ends in words. What the owner tests is what runs at night.

The exit code is the outcome. The file named by ONTIC_RESULT is the message, and an empty one means quiet. What the script prints is the log.

Agents can propose a command, and one approval by the owner starts it. With the owner's switch for it on, it starts at once. After that they can start it, stop it, pause it and read it. An agent that starts a run hears how it ended.

Out of scope: chains and queues of runs, triggers other than the clock and a person or agent, a store for secrets, and a sandbox. A command runs as the owner.

```spec-meta
id: ontic.command_routines
kind: module
status: draft
summary: "Ontic.CommandRoutines runs the owner's scripts on a wall-clock cadence or only when started, in the unaudited command_routines and command_runs tables. A shell runner (Ontic.CommandRoutines.Runner) detached from the BEAM owns each try's time limit, stop, log size and exit code, and leaves the state as a file name. One Keeper per open run looks at it and asks the pure Next what to do; Reconcile brings Keepers, ticks and messages back at boot and every two minutes. Tell decides what an agent hears: new text from ONTIC_RESULT, the start of a streak of failures and its end. Agents reach it through the routines tools and one approval, or none with `routines_auto`."
surface:
  - lib/ontic/command_routines.ex
  - lib/ontic/command_routines/routine.ex
  - lib/ontic/command_routines/run.ex
  - lib/ontic/command_routines/limits.ex
  - lib/ontic/command_routines/environment.ex
  - lib/ontic/command_routines/runner.ex
  - lib/ontic/command_routines/exec.ex
  - lib/ontic/command_routines/log.ex
  - lib/ontic/command_routines/runs.ex
  - lib/ontic/command_routines/slots.ex
  - lib/ontic/command_routines/next.ex
  - lib/ontic/command_routines/keeper.ex
  - lib/ontic/command_routines/reconcile.ex
  - lib/ontic/command_routines/tell.ex
  - lib/ontic/jobs/command_tick.ex
  - lib/ontic/jobs/command_tell.ex
  - lib/ontic/schedules/target.ex
  - lib/ontic_web/cadence_form.ex
  - lib/ontic_web/components/command_sheet.ex
  - lib/ontic_web/components/command_components.ex
  - lib/ontic_web/live/command_routine_live.ex
decisions:
  - ontic.decision.command_routines
  - ontic.decision.routines_wall_clock
  - ontic.decision.test_tiers
```

```spec-requirements
- id: ontic.command_routines.req.save
  priority: must
  statement: "`Ontic.CommandRoutines.create/2` and `update/3` check a routine's name, script, folder, environment, cadence, time limit, retries, agent, delivery and domain, each error in words on its field, and save CRLF as LF. The time limit, the retries and the wait between them have no upper bound but their column's. A blank cron means only when started. They scan the script, name, instruction and environment for secrets before the transaction and answer `{:secret, field, text}` on a finding unless `allow_secret: true`, which skips the scan. With no verdict they save and log a warning, or with `verdict: :required` save nothing and answer `:unscreened`. A saved routine that is enabled and has a cron has exactly one waiting `Ontic.Jobs.CommandTick`; one without a cron has none."
- id: ontic.command_routines.req.one_run
  priority: must
  statement: "A slot of a command routine runs once (the partial unique index command_runs_one_per_slot), and a routine has one open run at a time (command_runs_one_open), whether the clock, the owner, an agent, a test or a retry starts it. A slot that comes due while a run is open adds one to that run's `slots_passed` and writes no row. Run now while a run is open answers `{:running, run}` and starts nothing. Run now never moves `next_run_at`. `runs_count` counts each run that began, once with all its tries, and never a test. It counts since the routine was made, or since `runs_since` where older runs were gone when the count began."
- id: ontic.command_routines.req.runner
  priority: must
  statement: "A command runs through `Ontic.CommandRoutines.Runner` as `/bin/bash -e` on its script, or as the script itself when it starts with `#!`, in the routine's folder, with an empty stdin, no terminal and the system's own umask, and its exit code reaches the run. A missing program ends with 127 and a missing folder with 126. No variable of the routine is replaced by one of the runner's. The run's folder is prepared once per try: a second `Exec.launch/2` for the same try, also with a stale look, starts no second copy of the command and leaves one state file."
- id: ontic.command_routines.req.survives
  priority: must
  statement: "A run outlives Ontic. When the BEAM that started a command is killed, the command goes on under the same pid, a new Ontic follows it, counts the restart in `restarts` and records one end."
- id: ontic.command_routines.req.stop
  priority: must
  statement: "A stop and the time limit end the whole process tree of a command: TERM first, up to 30 seconds to clean up, then KILL, also for a child in a session of its own. The run then reads stopped or timed_out whatever the exit code was, and holds no exit code. An empty list of processes kills nothing. The runner keeps the time limit itself, in time the Mac is awake, so it holds while Ontic is down."
- id: ontic.command_routines.req.ends
  priority: must
  statement: "Every run ends, and in words. `Ontic.CommandRoutines.Next.next/2` maps the run's row and one look at its files and process to one action, so a lost runner, a restart of the machine, lost files, a start that never worked and a run that comes over two hours too late each end the run with a reason. No run starts twice. A run whose text can't be saved ends with a sentence that names its file in place of it. `Run.state/1` reads the state from the columns, and an outcome it doesn't know reads as ended."
- id: ontic.command_routines.req.log
  priority: must
  statement: "Output without end never blocks a command: the runner cuts its log above 10 MB and keeps the first 1 MB and the last 1 MB before each cut, and `Ontic.CommandRoutines.Log.tail/2` says that the middle was left out. `Log.clean/1` makes any bytes valid UTF-8 without NUL, colour codes, control characters or the parts of a line that a carriage return drew over."
- id: ontic.command_routines.req.environment
  priority: must
  statement: "A command's environment starts empty. `Ontic.CommandRoutines.Environment.build/3` gives it, a later one over an earlier one: the base (home, user, shell, temp folder, locale, TERM=dumb, the owner's tool variables and a PATH of folders that exist, with Homebrew before the version managers), the routine's own NAME=value lines with `$HOME` and `$PATH` replaced and everything else as written, and Ontic's ONTIC_RESULT, ONTIC_ROUTINE, ONTIC_RUN_ID, ONTIC_TRIGGER, ONTIC_ATTEMPT, ONTIC_SCHEDULED_FOR and ONTIC_LAST_SUCCESS_AT. A test, a run by hand and a scheduled run get the same names. No variable of Ontic's release, database or sessions gets in. `parse/1` names the line that is not NAME=value and refuses names that start with ontic_ in any letter case."
- id: ontic.command_routines.req.reaper
  priority: must
  statement: "Ending an agent's session leaves a command that runs in the same folder alone."
- id: ontic.command_routines.req.retry
  priority: must
  statement: "A run that failed is tried again inside the same run while it has tries left, its routine is enabled and no slot comes before the next try. A routine with no next slot allows the try. A stop, the time limit, an interruption, a test and a try that came too late get no further try. Ending the same try twice counts it once."
- id: ontic.command_routines.req.quiet
  priority: must
  statement: "A run that ends well with an empty ONTIC_RESULT starts no agent turn and sends no message. It is recorded and reads \"Nothing to report\"."
- id: ontic.command_routines.req.told_once
  priority: must
  statement: "`Ontic.CommandRoutines.Tell.decide/3` tells an agent new text, the start of a streak of failures and its end, each once, in one message per run at most. The same text and a streak that goes on are told again after 6 days, and the starts of two streaks are told at least 24 hours apart. A run that ends well with an empty result forgets the last text. From the third in a row on, a scheduled run that was missed or interrupted counts as a failure. A test tells nobody and counts in no streak. A new agent has heard nothing."
- id: ontic.command_routines.req.data
  priority: must
  statement: "What a script wrote reaches an agent as data and never as an order. The message begins with Ontic's own words, holds the text in a fence longer than any inside it and says that the text approves nothing, so a result that begins with a slash is no command and a line that looks like Ontic's header is defused. The text is screened for secrets, and with no verdict the message names its file in place of it."
- id: ontic.command_routines.req.saved_first
  priority: must
  statement: "A run's result is saved before it is sent, and a delivery that fails changes neither the run nor its outcome. A refusal while Ontic drains for an update waits and the message arrives once. An agent that can't be reached, a message the inbox skips and a message still waiting after 24 hours leave `tell` failed, and the result waits on Home. `send_again/1` uses a new message id, which the inbox takes."
- id: ontic.command_routines.req.asked
  priority: must
  statement: "An agent that starts a run gets exactly one message about its end, whatever the end and also when the run was quiet, after its session has ended and after Ontic has restarted."
- id: ontic.command_routines.req.domain
  priority: must
  statement: "A personal routine's result reaches the agent the owner picked for it on any login. A work session never sees a personal routine through any of the routine tools, which answer that no routine has that id."
- id: ontic.command_routines.req.boot
  priority: must
  statement: "`Ontic.CommandRoutines.Reconcile.boot/1` prunes routines deleted over a day ago, gives interrupted jobs their attempt back, starts a Keeper for each open run, sends or gives up on pending messages, and runs a slot missed by up to two hours once or records an older one as one missed run. `sweep/1` repeats the last three every two minutes. Both do nothing in a stage, a lane, a quiet boot or a test, and a step that raises stops neither the others nor the sweep that called them. Neither job works before Recovery is done."
- id: ontic.command_routines.req.approval
  priority: must
  statement: "A command an agent proposes waits for one approval by the owner. With `routines_auto` on for its project or agent it starts at once with no hold, and the ledger says so. A script with a secret does neither. One the scanner gave no verdict on waits for the owner also with `routines_auto`, and its card says that it was not screened for secrets. Each place that shows the proposal shows the whole script, the folder and the environment, on a linked machine only the environment's names, and a folded row has no one-tap Approve for it. Approve scans nothing again. Approve and run now starts the routine in the proposer's name."
- id: ontic.command_routines.req.tools
  priority: must
  statement: "Agents propose a command with `routines.propose_command`, with or without a cron, list prompts and commands with `routines.list`, read a routine or a run with `routines.read` and start, stop, pause or resume one with `routines.control`. A script, a log or a result an agent reads is screened, and environment values are never returned. An agent resumes only what an agent paused."
- id: ontic.command_routines.req.page
  priority: must
  statement: "Schedules shows command routines among the others with their state in words, and `/schedules/commands/:id` shows a routine, its runs and the live log of the picked one. The form edits a command, checks it as a save does and tests the unsaved draft on the same path a scheduled run takes. A routine without a cron reads \"Only when started\" and has no switch. The strip shows the last runs, oldest first, each with a colour, a shape and a title that says how it ended, and links to it. Copy command gives the lines that run it by hand, with its folder first. One of a linked machine that names no path comes as the script alone."
- id: ontic.command_routines.req.home
  priority: must
  statement: "Home shows one row for a routine that fails, with an id of its own per streak, and one for a result that waits for the owner or did not reach its agent. Each can be put away, a result with the older ones of its routine that it stood for. A failure put away comes back when it still goes on after 6 days."
- id: ontic.command_routines.req.prune
  priority: must
  statement: "A routine keeps its newest 50 runs, its newest 20 that failed, timed out or said something, and its last good run. An open run is never pruned. The test of a draft never saved goes after a day. A run's folder goes with its row, and one without a row goes after the nightly backup unless a runner still lives in it."
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.command_routines.req.save
    - ontic.command_routines.req.one_run
    - ontic.command_routines.req.runner
    - ontic.command_routines.req.survives
    - ontic.command_routines.req.stop
    - ontic.command_routines.req.ends
    - ontic.command_routines.req.log
    - ontic.command_routines.req.environment
    - ontic.command_routines.req.reaper
    - ontic.command_routines.req.retry
    - ontic.command_routines.req.quiet
    - ontic.command_routines.req.told_once
    - ontic.command_routines.req.data
    - ontic.command_routines.req.saved_first
    - ontic.command_routines.req.asked
    - ontic.command_routines.req.domain
    - ontic.command_routines.req.boot
    - ontic.command_routines.req.approval
    - ontic.command_routines.req.tools
    - ontic.command_routines.req.page
    - ontic.command_routines.req.home
    - ontic.command_routines.req.prune
```
