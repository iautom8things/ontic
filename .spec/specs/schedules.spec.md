# Routines

The owner wants some prompts to go out on their own: a weekday morning brief, a Friday digest, a daily sweep of errors and open pull requests. Before this subject the only clock in Ontic belonged to agents. A watch wakes a session the agent asked to check back on, and a PR watch wakes it when GitHub changes. Neither lets them write a prompt once and have it sent every weekday at 08:30.

A routine is that prompt. They name it, picks one of their chat agents, picks a cadence and says where it lands: one thread named after the routine, reused by every run, or the agent's main chat. Ontic sends it on the wall clock of this machine, so 08:30 stays 08:30 across a daylight saving change. The cadence is a five-field cron expression and nothing else; the page reads it back as Daily, Weekdays, Weekly, Hourly or Custom. It may run every minute. For a prompt, the form says how many model turns a day that is.

The prompt reaches the agent as the owner's own words. The inbox header says it is their routine, sent on schedule or run by hand, and never "Not from the owner". The name and prompt are screened for secrets at save. A profile the owner turned off is refused at save, where it shows in the sheet, and again at every run, where it records a skipped run. An agent can propose a routine, which waits for the owner's approval unless its instructions let it start routines on its own.

A routine can also run a script with no agent and no tokens. Those are command routines, with tables and rules of their own in ontic.command_routines. Both stand on /schedules and share the cadence and the way to a thread.

Out of scope: a distinct header for a routine's message in the thread stream.

```spec-meta
id: ontic.schedules
kind: module
status: draft
summary: "Ontic.Schedules keeps the owner's routines in the unaudited schedules and schedule_runs tables: a name, a prompt, a chat agent, a five-field cron expression read on this machine's wall clock by Ontic.Schedules.Cadence (DST-safe), and delivery into the routine's own thread or the agent's main chat. One Ontic.Jobs.ScheduleTick on the watches queue waits per enabled routine; a slot runs once (a partial unique index per scheduled slot), moves the routine to its next slot in the same transaction, and reaches the agent through Ontic.Watches.Deliver.to_target/4 under the message id sched-<run id>, stamped as the owner's routine. Saves screen a new name or prompt for secrets, which the owner can pass with Save anyway, and check that the agent's profile is on; runs check it again and record a skipped run when it is off. Delete only marks deleted_at so Undo restores it, and Reconcile prunes it a day later. At boot a slot missed by two hours or less runs once and an older one records one skipped run. The page can stop any agent watch or PR watch by id, and reads Ontic's own nightly work from the running crontab."
surface:
  - lib/ontic/schedules.ex
  - lib/ontic/schedules/schedule.ex
  - lib/ontic/schedules/run.ex
  - lib/ontic/schedules/cadence.ex
  - lib/ontic/schedules/reconcile.ex
  - lib/ontic/jobs/schedule_tick.ex
  - lib/ontic/watches/deliver.ex
  - lib/ontic/runtime/inbox.ex
  - lib/ontic/runtime/recovery.ex
  - lib/ontic/watches.ex
  - lib/ontic/pr_watcher.ex
decisions:
  - ontic.decision.routines_wall_clock
  - ontic.decision.command_routines
  - ontic.decision.test_tiers
```

```spec-requirements
- id: ontic.schedules.req.wall_clock
  priority: must
  statement: "`Ontic.Schedules.Cadence.next/3` answers the first run of a five-field cron expression after now, in UTC, on the wall clock of this machine's zone read through `Ontic.Ops.LocalZone`: it shifts now into the zone, asks `Oban.Cron.Expression.next_at/2` for the next wall time as if it were UTC, then reads that wall time back in the zone. A weekday 08:30 routine checked on Fri 2026-03-06 at 09:00 EST runs Mon 2026-03-09 at 08:30 EDT, 12:30Z. A wall time the clocks skip runs at the first minute after the gap; one they repeat runs once, the first time. `preset/1` reads the expression back as daily, weekdays, weekly, hourly or custom, and `phrase/1` says it in words: Daily at 09:00, Weekdays at 08:30, Fridays at 16:00, Every hour at :15, else Custom schedule."
- id: ontic.schedules.req.expression
  priority: must
  statement: "`Ontic.Schedules.Cadence.check/1` refuses an expression that is not five fields that parse, `@reboot`, and a day that none of its months has, such as February 30, so no search for the next run goes on without end, each in words a form can show: \"That schedule does not read as minute, hour, day, month and weekday.\" and \"That schedule never comes, since none of its months has that day. Pick another day or month.\" It sets no least time between runs. `runs_a_day/1` answers how often an expression runs on a day it runs at all."
- id: ontic.schedules.req.save
  priority: must
  statement: "`Ontic.Schedules.create/3` and `update/4` check a nonempty name and prompt in full, trimming only the display title of a new thread to 120 code points. They also check a chat agent, the cadence (`Cadence.check/1`) and the delivery (own_thread, the default, or main_chat), screen a new name or prompt through `Ontic.Secrets`, answering `{:error, {:secret, field, text}}` on a finding or on no verdict unless `allow_secret: true`, and ask `Ontic.Domains.refusal/1` for the agent's current profile, answering `{:error, {:refused, text}}` that names the agent and the disabled profile. A saved routine stores its agent's project and domain, sets `next_run_at` to its next slot and inserts one waiting `Ontic.Jobs.ScheduleTick` for it, on the watches queue, in the same transaction."
- id: ontic.schedules.req.tick
  priority: must
  statement: "A scheduled `Ontic.Jobs.ScheduleTick` runs only while its routine is enabled, not deleted and still due at its slot; otherwise it ends quietly. In one transaction it inserts the run row (the partial unique index schedule_runs_one_per_slot keeps one scheduled run per slot), moves `next_run_at` to the next slot after now and inserts that tick, so a failed or skipped run never stops the routine. A routine whose agent's profile is off records a skipped run that says so and sends nothing. Otherwise the prompt goes to the routine's own thread, made on its first run with the routine's name as its title and again if archived (`Ontic.Threads.create/3` for a project's lead agent, `create_standalone/2` for the rest), or to the agent's main chat, through `Ontic.Watches.Deliver.to_target/4` with the message id sched-<run id>; the run then reads sent with its thread and session, or failed with words. A refusal while Ontic drains for an update waits 30 seconds and the tick asks again, with the run left open and one message in the inbox (`Ontic.Runtime.Inbox.message_ids/1`). Each routine keeps its newest 20 runs. `runs_count` counts each run that was sent, once however often its tick tried, and a skipped or failed one never. It counts since the routine was made, or since `runs_since` where older runs were gone when the count began. Run now (`run_now/1`) inserts a manual tick with its own run id that never moves `next_run_at`. A save that changes the routine's agent forgets its thread, so the next run makes one of the new agent's own."
- id: ontic.schedules.req.framing
  priority: must
  statement: "A routine's prompt carries `via: \"schedules\"`, and `Ontic.Runtime.Inbox` stamps it \"[Ontic: the owner's routine \\\"<name>\\\", sent on schedule.]\", or \"run manually.\" for Run now, with the name on one line and no brackets or quotes. It never reads \"Not from the owner\"."
- id: ontic.schedules.req.lifecycle
  priority: must
  statement: "`set_enabled/3` pauses a routine (no `next_run_at`, no waiting tick) or resumes it at its next slot. `delete/2` only sets `deleted_at` and cancels the waiting tick, so `list/0` leaves it out; `restore/2` clears `deleted_at`, sets its next slot and inserts the tick again. Every save, pause, resume, delete and restore cancels the waiting scheduled tick and inserts the new one in one transaction, and broadcasts `{:schedules, id}` on `Ontic.Schedules.topic/0`."
- id: ontic.schedules.req.boot
  priority: must
  statement: "`Ontic.Schedules.Reconcile.boot/1`, which `Ontic.Runtime.Recovery.boot/1` calls right after `Ontic.Watches.Reconcile.boot/1`, deletes routines marked deleted more than a day ago, makes each tick the stopped VM left executing available again with its attempt given back, and for each enabled routine with no tick waiting runs a slot missed by up to two hours once, and records a slot missed by more as one skipped run, \"Missed while this machine was off\", moving the routine to its next slot. It never runs more than one catch-up. A tick that waited in the database through the outage is held to the same rule when it runs: more than two hours past its slot, it records the same skipped run and moves the routine on. Every tick snoozes until Recovery is done (`Ontic.Watches.ready?/0`)."
- id: ontic.schedules.req.maintenance
  priority: must
  statement: "`Ontic.Schedules.maintenance/1` reads Ontic's own scheduled work from the running Oban's Cron plugin, so config/runtime.exs stays the only list: Nightly backup, Claude protocol check and Home refresh, each with its cron line, which `Ontic.Schedules.cadence/1` says in words on the reader's clock as the page draws (Every 5 minutes for */5), the backup's last result from the newest nightly-*.dump file, or nightly-*.db on a SQLite build, and the protocol check's from `Ontic.Canary.latest/1`. A newest backup over 26 hours old reads as stuck, with one sentence that says so. Where no crontab runs, as in dev and test, it answers no rows."
- id: ontic.schedules.req.backup_catch_up
  priority: must
  statement: "Once per boot where background work runs, `Ontic.Schedules.catch_up_backup/1` queues `Ontic.Jobs.Backup` for 5 minutes later when the newest nightly backup is over 26 hours old. At most one backup job waits or runs at a time, so a restart adds none. Where no crontab runs, or no nightly backup exists yet, it queues nothing."
- id: ontic.schedules.req.stop_watches
  priority: must
  statement: "`Ontic.Watches.cancel_by_owner/2` ends one active or paused agent watch by id, whatever its target, as cancelled, and broadcasts on the watches topic. Schedules pages through watches in a bounded window and shows each watch’s wake count, slowdown and hold reason. Each paused watch opens one Keep or Stop card there. Keep expires a watch already past its deadline. Otherwise it clears the quiet streak and resumes after the configured interval. Stop cancels it. `Ontic.PrWatcher.stop/2` stops one active PR watch by id and broadcasts on the PR watches topic, and `PrWatcher.list(active: true)` lists only the watches still polled."
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.schedules.req.wall_clock
    - ontic.schedules.req.expression
    - ontic.schedules.req.save
    - ontic.schedules.req.tick
    - ontic.schedules.req.framing
    - ontic.schedules.req.lifecycle
    - ontic.schedules.req.boot
    - ontic.schedules.req.maintenance
    - ontic.schedules.req.backup_catch_up
    - ontic.schedules.req.stop_watches
```
