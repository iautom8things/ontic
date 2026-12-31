# Sentry triage

A work project can watch a Sentry project. Ontic then keeps a row for each issue that matters, says how it stands and follows it until it is fixed. No model reads Sentry.

```spec-meta
id: ontic.sentry
kind: module
status: draft
summary: "Ontic.Sentry watches Sentry projects for work projects. One machine, the Home of a link, keeps a row for each issue. The machine with the login reads, and sends how things stand (ontic.events.states). A ticket on a shared board says who is Home. There is no page yet, so nothing starts a watch. Without one there is no job, query or request."
surface:
  - lib/ontic/sentry.ex
  - lib/ontic/sentry/link.ex
  - lib/ontic/sentry/incident.ex
  - lib/ontic/sentry/question.ex
  - lib/ontic/sentry/state.ex
  - lib/ontic/sentry/observe.ex
  - lib/ontic/sentry/known.ex
  - lib/ontic/sentry/claim.ex
  - lib/ontic/sentry/setup.ex
decisions:
  - ontic.decision.sentry_triage
  - ontic.decision.test_tiers
```

```spec-requirements
- id: ontic.sentry.rows
  priority: must
  statement: "A link (`sentry_project_links`) ties one Sentry project in one environment to a project of Ontic. A Sentry project has at most one link that has not ended. An issue has one row for each link (`sentry_incidents`), with a number that counts up in the link and never a second one, however often it comes back. A question to the PM is a row too (`sentry_asks`). A ticket belongs to one row at most. The rows are kept for good, also when the link ends. The title of an issue is in none of them."
- id: ontic.sentry.states
  priority: must
  statement: "`Ontic.Sentry.State` is pure: a row, an input with its time and the link's settings give changes and what to do, or nothing. A row begins as new, or as came back when Sentry says so. It opens when its issue is new since the baseline or came back, and has 3 events or 2 users, or is fatal. Then it is asked, being fixed, deployed and watched, and it closes after 24 quiet hours that were watched without a break, or as noise or by hand. What comes back after its close begins a new episode, and the old one stays in its history. Each change leaves a line in the row's log, of which the newest 100 stay."
- id: ontic.sentry.observe
  priority: must
  statement: "`Observe.take/4` saves the states of a page in the transaction that notes them as taken, so none is lost and none counts twice. One that is not whole, such as an issue without its times or with a count that is no number, is left out and logged, and the rest of the page counts. The first state of a watch is its baseline: what was there opens no row, and nothing later moves it, also when the machine slept meanwhile. A project without an issue has an empty baseline, and its first issue is new. A time that nobody read is noted as a gap, and quiet time counts from anew. Every write goes through `Ontic.Sentry.write/3` under the link's lock. It changes nothing unless this machine is the link's Home under the number the caller has, and the link is neither paused nor ended. So an old copy of the database on another machine writes nothing."
- id: ontic.sentry.known
  priority: must
  statement: "A type or file that Sentry names can be made up by whoever sends the error. `Known.names/3` lets a type through only when the default branch of the project's repo has it as a whole word or it is on a short list of the languages' own, and a file only when exactly one file of the repo ends in the same two or more parts. It answers the repo's own path. Everything else is left out."
- id: ontic.sentry.claim
  priority: must
  statement: "Each Sentry organization has one claims board, a work board with a Git remote, with one ticket for each Sentry project. Its comments name the machine and the number of each ownership, and lines are only added. `Claim.take/4` syncs, reads who holds it, adds its line, syncs and reads again. When another line is there now it takes its own back. So two machines at the same moment are at most one owner, whatever login, project or board each has. A board without a remote or that does not answer gives no claim. Closing the ticket by hand frees nothing. A stop writes how many rows there are and their digest, and frees the place for the same machine with the same rows alone. Another machine, or an old copy of the rows, is refused. A claim of this machine with a number above that of its link is left from a setup that was cut off. The next setup here gives it back and goes on, and no other machine can."
- id: ontic.sentry.setup
  priority: must
  statement: "`Setup.watch/4` starts a watch for a work project that this machine leads, with one board and one repo here, on a login of this machine or a linked one. One setup of a Sentry project runs at a time on a machine. The first watch of a machine asks every linked machine for work which claims board it knows for the organization, and needs an answer from all. Another board than one of them, or this machine, knows is refused. The claim comes first. Then the link, its subscription and, for a login here, the hold on the place are saved in one transaction that looks again whether the project may. When that or the reader refuses, the claim is given back. Every refusal is a sentence, also that this machine's name does not fit a claim. A place that this machine watched before gets its old link with all its rows, a higher `home_gen` and `wish_gen` and a new baseline, so what happened in between opens nothing and is noted as a gap. `Setup.stop/2` pauses the link, ends its subscription, writes the stop on the claim and ends it. When the board does not answer it stays paused, and can be stopped or started again."
- id: ontic.sentry.subscribed
  priority: must
  statement: "A link is a target of a subscription (`sentry_link`) that takes states and is never woken. The question to a linked machine carries its `home_gen`, `wish_gen` and last state, and never asks for text. With the login here its states come in the transaction of the read, with the same numbers and the same first state, and the login is bound to who is signed in. The subscription ends with its reason when the link was stopped or is of another machine, and is paused when its project is no longer work. Turned off and on in Services, the login is bound anew, the baseline stays and the time between is a gap. The Watches page shows the link as a row that leads to its project."
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.sentry.rows
    - ontic.sentry.states
    - ontic.sentry.observe
    - ontic.sentry.known
    - ontic.sentry.claim
    - ontic.sentry.setup
    - ontic.sentry.subscribed
```
