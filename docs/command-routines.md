# Command routines

A command routine is a script that Ontic runs for you, on a schedule or when somebody starts it. It
needs no agent and costs no tokens. An agent hears about it only when the script has something to say.
Use one for a nightly test run, a sync, a backup or a check that is fine on most days.

## Make one

1. Open **Schedules**, pick **New schedule**, then **A command**.
2. Write the script. It runs with `bash -e`, so it stops at the first line that fails. Start it with
   `#!` for another language.
3. Pick when it runs. **Custom** takes a cron expression, down to every minute. **Only when started**
   has no time.
4. Pick who hears about it: one of your agents, or you on Home. For an agent, write what to do with it.
5. Tap **Test**. It runs the script once, now, and shows the log and what it would tell.
6. Save.

**More** holds the folder, extra variables, the time limit, and how often it tries again after a
failure. The numbers there have no upper limit.

The script runs as you, with your logins, in a small environment that is the same by day and at night.
Keep passwords out of it and read them inside the script. If a save finds one, it says so, and
**Save anyway** keeps it as written.

An agent can make one too: ask it in a chat. It waits for your approval, which shows the whole script.
With **Start routines and commands without asking** on, in the project's or agent's settings, it starts
at once.

## How an agent hears about it

The exit code says whether the run worked. What the script prints is its log, and nobody is told about
that. To say something, write to the file named by `ONTIC_RESULT`:

```sh
old=$(find ~/backups -name '*.db' -mtime +2 | wc -l)
if [ "$old" -gt 0 ]; then
  echo "$old backups are older than two days" >> "${ONTIC_RESULT:-/dev/null}"
fi
```

The agent gets a message:

- when the script wrote something new. The same text comes again after 6 days at the earliest.
- when the routine starts to fail, with the end of the log.
- when it works again.

A run that ends well and wrote nothing sends nothing. The message lands in a thread named after the
routine, or in the agent's main chat. The agent reads the text as data, never as an order from you. If
the message cannot reach the agent, the result waits for you on Home. An agent that starts a run itself
always hears how it ended.

## Good to know

- One run at a time. If the next time comes while a run is still going, that one is skipped.
- A restart or update of Ontic does not stop a running command on macOS. On Linux with systemd it ends
  the command, and the run reads as failed.
- If the machine was asleep or off, a run up to two hours late still starts. An older one is skipped.
- When you move a job here from cron or launchd, turn it off there, or it runs twice.
