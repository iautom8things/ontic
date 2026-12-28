# Evals: timed sweeps

A sweep tries an agent's text without one of its parts, again and again on a cadence, and brings the owner at most one change that came out right twice. Nobody has a sweep unless the owner set one up. This spec covers the records, the choice of the next part, how the rounds are read, and what yes, Undo and Skip do. No routine starts a sweep yet and no card shows one.

```spec-meta
id: ontic.evals_sweeps
kind: module
status: draft
summary: "Ontic.Evals.Sweeps picks the next part an owner marked, reads the verdicts of its experiments together, and saves the text without the part as a version on the owner's yes, with Undo. One change is open per sweep, a skipped change never comes back, and a text that changed meanwhile is never overwritten."
surface:
  - lib/ontic/evals/sweeps.ex
  - lib/ontic/evals/sweeps/change.ex
  - lib/ontic/evals/sweeps/sweep.ex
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
    - ontic.evals_sweeps.yes_saves_a_version
```
