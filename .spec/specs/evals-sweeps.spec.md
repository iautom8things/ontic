# Evals: timed sweeps

A sweep tries an agent's text without one of its parts, again and again on a cadence, and brings the owner at most one change that came out right twice. Nobody has a sweep unless the owner set one up. This spec covers the records, the choice of the next part, how the rounds are read, and what yes, Undo and Skip do. A sweep has a routine of its own. The agent's page links to its page.

```spec-meta
id: ontic.evals_sweeps
kind: module
status: draft
summary: "Ontic.Evals.Sweeps picks the next part an owner marked, reads the verdicts of its experiments together, and saves the text without the part as a version on the owner's yes, with Undo. One change is open per sweep, a skipped change never comes back, and a text that changed meanwhile is never overwritten."
surface:
  - lib/ontic/evals/folder_path.ex
  - lib/ontic/evals/sweeps.ex
  - lib/ontic/evals/sweeps/change.ex
  - lib/ontic/evals/sweeps/sweep.ex
  - lib/ontic/jobs/schedule_tick.ex
  - lib/ontic_web/components/sweep_components.ex
  - lib/ontic_web/sweep_setup.ex
  - lib/ontic_web/live/sweep_live.ex
decisions:
  - ontic.decision.evals
```

```spec-requirements
- id: ontic.evals_sweeps.only_marked_parts
  priority: must
  statement: "A sweep tries an agent's text without one part, a paragraph or an item of a list at its left edge. It tries only parts the owner marked for it, by the digest of the part, and a new sweep has none. A part whose words changed is no longer marked. So no rule that must stay is ever left out by itself."
- id: ontic.evals_sweeps.next_part
  priority: must
  statement: "`next/1` gives the first marked part that was not tried yet in this very text on this model. A part whose change the owner skipped or saved is not tried again for that agent in any text. While a change is tested or waits on the owner, nothing is next, and the database holds at most one such change for each sweep."
- id: ontic.evals_sweeps.proven_twice
  priority: must
  statement: "`outcome/1` reads the experiments of a change together, one for each task. A change is proven only when each of them says helps or no difference seen in the first round, the same in the second, and the same again after the safety tasks. Any other verdict in any round drops it. The second round is due only when every first one came out right."
- id: ontic.evals_sweeps.set_up
  priority: must
  statement: "`create/1` makes a sweep and its routine in one step, for the owner alone. It refuses a folder with no task, without both known cases or with fewer than 5 safety tasks, since no change could be proven there. `estimate/2` gives the most one change takes over both rounds, the safety tasks and the known cases: runs, minutes and tokens, the last two nil while no earlier run tells."
- id: ontic.evals_sweeps.example_of_the_running_build
  priority: must
  statement: "A stored path to Ontic's example of tasks is read as the example of the build that runs, for a suite, for a saved sweep and for a folder on the owner's list. An update that deletes an older build breaks none of them. Any other path stays as it was written."
- id: ontic.evals_sweeps.runs_on_a_routine
  priority: must
  statement: "The routine of a sweep starts its next change and wakes no agent. With nothing to try, or while a change is open, its run reads skipped, and when the sweep can not start it reads failed with the reason. Experiments that were paused go on. The marked part is the owner's answer for its own lines alone: when any other line would go, nothing starts."
- id: ontic.evals_sweeps.moves_on
  priority: must
  statement: "When an experiment of a change rests, `settle/1` reads all of them. Once every first round is over and right it starts the second ones, which the owner agreed to by setting the sweep up. A proven change waits on the owner. A dropped one, or one with an experiment stopped by hand, stops its other experiments and brings nothing. A change whose runs say nothing, because the program was updated or a known case came out wrong, is forgotten and tried again by a later run."
- id: ontic.evals_sweeps.page
  priority: must
  statement: "/evals/sweeps/:agent sets up the sweep of a chat agent. It lists the parts of its instructions, each with a switch that is off at first, and beside them what a rule is about that is never left out. The owner has to say that no marked part is about one of these, and marking another part asks again. The page shows the most runs, the time and the tokens one change takes, and says what a folder of tasks lacks, before anything is set up. Setting it up runs nothing. An agent that has a sweep gets its marks back to change, and its time is changed or deleted under Schedules. Sweep under an agent's instructions opens this page. An unsaved edit hides that link, and an agent with no instructions has none."
- id: ontic.evals_sweeps.linked
  priority: must
  statement: "/instances/:instance/evals/sweeps/:agent is the same page for an agent of a linked machine. Sweep under the agent's instructions there opens it while that machine says capabilities.eval_sweeps. `OnticWeb.SweepSetup` reads and saves for both pages: for a linked machine it asks `GET /peer/v1/operator/experiments/sweep` when the page opens and for another folder, and `POST` sends Save once. A sweep spends a login of that machine each time, so the button names the machine and the login (Set up the sweep on annex with Claude acme). Save names the version of the agent and of its sweep that the page showed. When either changed since, nothing is set up, so a Save that arrives twice makes no second sweep, and the marks stay on the page. The form is in the first draw, before that machine answers, so a typed folder and the picked time come back after a reconnect. Only the owner's key over a link that sees the whole machine gets any of this (`OnticWeb.Peer.WholeMachine`), and no tool of an agent holds it."
- id: ontic.evals_sweeps.card
  priority: must
  statement: "A change that waits on the owner is one row under Decide on Home, read from the sweep's own table. Its card shows the part that would go, how many runs of the second round came out right with and without it for each task, the safety runs, and how large a difference could still hide when none was seen. Save names the version it makes, Skip clears the card, and both have an Undo. When the instructions changed since the test, the card says so and offers no Save. A linked machine does not show it."
- id: ontic.evals_sweeps.yes_saves_a_version
  priority: must
  statement: "The owner's yes saves the agent's text without the part as a new version, only while the text is the one the sweep tested. Otherwise it saves nothing and says that the text changed. Undo restores the version before it and lets the change wait again, and does nothing when a later version was saved. Skip settles the change. A second yes, Undo or Skip on a settled change does nothing."
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.evals_sweeps.only_marked_parts
    - ontic.evals_sweeps.next_part
    - ontic.evals_sweeps.proven_twice
    - ontic.evals_sweeps.set_up
    - ontic.evals_sweeps.example_of_the_running_build
    - ontic.evals_sweeps.runs_on_a_routine
    - ontic.evals_sweeps.moves_on
    - ontic.evals_sweeps.page
    - ontic.evals_sweeps.linked
    - ontic.evals_sweeps.card
    - ontic.evals_sweeps.yes_saves_a_version
```
