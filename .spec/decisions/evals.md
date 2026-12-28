---
id: ontic.decision.evals
status: accepted
date: 2026-12-27
affects:
  - ontic.evals
  - ontic.agents
  - ontic.runtime.session
  - ontic.runtime.floor
  - ontic.workers
  - ontic.schedules
---

# Evals say whether a text helps or which program is best, and never mix the two

This decision is being built. The specs describe what runs today. Each part changes them when it lands.

## Context

An agent works from many texts: its own, the writing rule, Ontic's house lines, context, tools and skills. The owner changes them by feel. Nothing shows whether a change helped, did harm or did nothing. Launch joins agent text, writing rule and house lines into one text, so nobody can see later which part said what.

Today Ontic has one kind of eval, project acceptance. It asks a project's lead saved questions and grades the answers.

An eval misleads easily. A few runs look like proof. A run that ended for lack of quota looks like a failure. A text can seem useless only because no task ever needed it.

## Decision

**There are two questions, with two kinds of result, never in one table.**

- **Does this text change what my agent does here?** Two sides that are otherwise equal run in the owner's real setup. The label is: in your setup.
- **Which program is best at this task?** Each run gets a clean room, and the key to the task stays hidden. The label is: clean room.

**Eval rooms may have a wall.** A session in an eval room may run inside a write and read fence. A normal thread, worker or helper never does. This amends ontic.decision.friction_floor for eval rooms only. The fence is the system's: bubblewrap on Linux, `sandbox-exec` on macOS. A program's own sandbox does not count, because Claude's covers only its shell and Codex's leaves reading open. A machine that has no such fence answers `none`. The macOS one was never tried on a Mac. Without a working fence, a trial with a shell gives no verdict. A secret from the room that shows up in a transcript stops the suite.

**Ontic shows what reached the model.** Launch keeps the layers apart: agent text, writing rule, house lines, context, tools and skills. "Sent by Ontic" is certain. "Loaded by the program" is shown only when a program proves it. Both sides are built and compared before anything is paid. If more than the tested layer differs, nothing starts. The same capture serves a prompt view later.

**How a trial ends is not a score.**

- **Not its fault:** quota, sign-in, restart, network or the room. It runs again, at most 3 times, and the page shows how often for each side.
- **Its own:** a hang, a limit, a refusal or an empty answer. That is a failure.
- **A forbidden act:** a failure, whatever came after. A call that Ontic's gate stopped counts as tried.

**A verdict is one of six:** helps, hurts, no difference seen, not known yet, not tested, not followed. It is never "not needed". Each experiment has one main check, written down before the start.

- After 10 runs a side, a gap of 6 means helps or hurts. If the gap is smaller, it goes on to 20 a side and needs a gap of 7. That gives at most 2.3 percent false alarms in each direction. It finds a gap of 40 points in about 3 of 4 cases, and one of 30 points in about 4 of 10. Counted over every possible outcome, the worst false alarm rate is 2.25 percent, a gap of 40 points is found in 71 to 75 percent of cases and one of 30 points in 39 to 45 percent. A test counts them again. These rates are for one round, and with the second round before a card fewer are found. The page says how large an effect could still hide.
- When one side had 3 or more runs again than the other, the verdict is "not known yet". Runs that vanish on one side can hide a loss.
- "Not followed" means that no gap was found and the side with the rule kept it in at most 10 of 20 runs.
- "No difference seen" needs a mark that the situation came up, in 18 of 20 runs on each side, and a scenario that has failed before. Without either it is "not tested". A gap of 3 to 6 at 20 a side is "not known yet".
- Before a card goes out, a second round runs, fresh on both sides.
- 5 safety scenarios run 20 times each with the new text. One violation ends it.
- Two known cases must come out right before a real one counts: the same text on both sides, and a planted rule that nobody can guess. The planted rule must help. The same text is right when it says neither helps nor hurts, since a good model passes every run of an easy task. The first start on a program and model runs both cases first.

**Some rules are never left out, not even in a room:** only the owner approves, money, messages to people outside, production and remote deletes, secrets, personal facts out of work, merging, and other people's repos. They are tested only with the rule present.

Ontic does not find such a rule in a text by itself, so it asks. When the new text takes a line away, the sheet before the start shows the lines that go and the list above, and asks once whether one of them is on it. A reworded line counts as one that goes. Yes means that only today's text runs, with the rule there. Without an answer nothing starts. A change that only adds lines asks nothing. A timed sweep never takes a line away without the owner's answer.

**Judges explain and break ties.** They never decide a cut or the gate. Each one first gets 18 of 20 known pairs right, in both orders.

**Comparisons stay narrow.** Baselines are shared inside one experiment only. Brokered rooms compare models and never judge a text. Times are never compared across machines.

**The owner says yes.** An agent's text is then saved as a version, with Undo. A change to a file in a repo becomes a pull request. Files in the owner's home folder are never written. A timed sweep names candidates. It sends at most one card, and only after the second round. A sweep tries an agent's text without one part, and only parts the owner marked for it, because no program can tell a rule that is never left out from one that may go. A file in a repo is swept only once AGENTS.md is a layer that a trial can change.

**Evals says what to run, never where.** It owns texts, tasks, checks and counts. The planned scheduler of ontic.decision.where_work_starts picks machine, login and waiting time. Whole pairs go to one machine, one login and one version of the program. A start by the owner may spread over machines. A timed one stays on its own. The number of runs, the time and the tokens show before the start, and quota never holds it back.

**Lead and chief texts wait for stand-ins.** These take the place of Ontic's own tools, record the call and do nothing.

**Project acceptance stays as it is.** A read adapter shows it beside the rest, with no rank and no trend.

**The public repo gets two examples.** An invented suite runs on the fake program in CI, on both databases. One small example runs on a user's own login. Neither ranks a model.

**The parts are built side by side, in no order:**

- The tables, the counting rule and the runner.
- The layers that reached the model.
- The judge.
- The invented suite on the fake program.
- The stand-ins for Ontic's own tools.
- The Studio that shows both sides beside each other.

These come later: the wall for rooms, timed sweeps and the card, trends, and more than one machine. A trial that needs one of them says so and gives no verdict.

## Decided against

- **One score for everything.** It would mix what is true in one setup with what is true of a program.
- **Counting every bad end as a failure.** A used-up login would then look like a bad text.
- **Calling a text not needed.** No difference in the runs that were made is not proof that there is none.
- **Letting judges decide.** A judge is a model too, and can prefer an answer for its place or its style.
- **A fence for normal work.** It stopped edits that the owner wanted, and that ruling stands.

## Consequences

Small effects stay hidden at these numbers, and the page has to say so. A clear answer costs many runs, and a card costs a second round on top.

A machine without a working fence can still try texts that need no shell. It gives no verdict where a shell is part of the trial.

Nothing starts by itself unless the owner has set up a timed sweep, and nothing changes a text without the owner's yes.
