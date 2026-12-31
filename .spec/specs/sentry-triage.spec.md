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
  - lib/ontic/sentry/facts.ex
  - lib/ontic/sentry/days.ex
  - lib/ontic/sentry/effects.ex
  - lib/ontic/sentry/clock.ex
  - lib/ontic/sentry/ask.ex
  - lib/ontic/sentry/ticket.ex
  - lib/ontic/sentry/assignment.ex
  - lib/ontic/sentry/answer.ex
  - lib/ontic/sentry/answers.ex
  - lib/ontic/jobs/sentry_ask.ex
  - lib/ontic/jobs/sentry_start.ex
  - lib/ontic/sentry/narrow.ex
  - lib/ontic/jobs/sentry_ticket.ex
  - lib/ontic/jobs/sentry_names.ex
  - lib/ontic/jobs/sentry_clock.ex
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
  statement: "`Ontic.Sentry.State` is pure: a row, an input with its time and the link's settings give changes and what to do, or nothing. A row begins as new, or as came back when Sentry says so. It opens when its issue is new since the baseline or came back, and has 3 events or 2 users, or is fatal. Then it is asked, being fixed, deployed and watched, and it closes after 24 quiet hours that were watched without a break, or as noise or by hand. What comes back after its close begins a new episode, and the old one stays in its history. Each change leaves a line in the row's log, of which the newest 100 stay. A deadline that passed while the machine slept gets an hour, and no pause or quiet time moves. When the shadow ends, what it wrote is taken back out of every row. An open question of it begins as new when its issue had an event in the last 24 hours, and is closed as shadow when not. No ticket of the shadow stays wished for."
- id: ontic.sentry.observe
  priority: must
  statement: "`Observe.take/4` saves the states of a page in the transaction that notes them as taken, so none is lost and none counts twice. One that is not whole, such as an issue without its times or with a count that is no number, is left out and logged, and the rest of the page counts. The first state of a watch is its baseline: what was there opens no row, and nothing later moves it, also when the machine slept meanwhile. A project without an issue has an empty baseline, and its first issue is new. A time that nobody read is noted as a gap, and quiet time counts from anew. Every write goes through `Ontic.Sentry.write/3` under the link's lock. It changes nothing unless this machine is the link's Home under the number the caller has, and the link is neither paused nor ended. So an old copy of the database on another machine writes nothing."
- id: ontic.sentry.known
  priority: must
  statement: "A type or file that Sentry names can be made up by whoever sends the error. `Known.names/3` lets a type through only when the default branch of the project's repo has it as a whole word or it is on a short list of the languages' own, and a file only when exactly one file of the repo ends in the same two or more parts. It answers the repo's own path. Everything else is left out. `Ontic.Jobs.SentryNames` looks after the row is saved, since git may take a while, and writes nothing on a later episode. Without the repo on this machine the names stay out. A release is named only when the repo has its tag. No error or log line repeats a name that was not found."
- id: ontic.sentry.facts
  priority: must
  statement: "`Facts.get/2` looks up what Ontic knows around the incidents of a link: the 30 open and 30 newest merged pull requests in one request to GitHub, the tickets that carry the marker line of an issue in one list of the board, the workers here and those that a linked machine shows of the same board, and the newest release that ran. So many incidents cost as much as one. It takes 20 seconds at most and is kept for five minutes. A lookup that fails is named and never reads as nothing found. Titles and branches of pull requests are searched for short ids and not kept."
- id: ontic.sentry.effects
  priority: must
  statement: "What a change of an incident brings along is written in the transaction of the change. A ticket that several incidents share is wished closed only when all of them are, and open again when one comes back. An incident that closes without a ticket wants none. In shadow the row only says what its ticket would be, and a ticket from an earlier watch keeps its last wish until the shadow ends."
- id: ontic.sentry.ticket
  priority: must
  statement: "An incident has at most one ticket, titled with its short id and never with Sentry's title. One job for each ticket carries its key alone and brings it to the wish that stands then, so a close that runs late closes nothing that came back. It runs only while the watch is active. Each run syncs the board first and checks that the claim is still this machine's. A claim that was closed or has a newer owner pauses the watch. A board that does not answer gets no ticket however long it takes, and the row says so. A ticket is found by a whole line in its description. One from after the first try is taken, since a try that was cut off left it. An older one, or several, are named on the row and not taken. A ticket whose incident closed stays open, with the reason as a comment, while a worker or an open ticket below is on it, or when somebody opened it again after the quiet time. The sweep makes a lost job again."
- id: ontic.sentry.assigned
  priority: must
  statement: "A question goes to the thread or agent that leads the project on this machine, and is bound to that assignment: the number of the project's pin, the machine and the project's count in `project_leads`. The database raises that count in the statement that changes the lead agent, the lead thread, the pin's number, machine or tie, or the domain, or that archives, brings back or moves the lead thread. So a lead that went away and came back is another assignment. The clock takes a question back when the assignment is not the one of now and asks the present lead with full deadlines, at most twice in an episode. When the lead is on another machine, two machines hold the pin, there is no lead or the project is not work, nobody is asked. The question then says why in `about.nobody`, and its deadlines and tickets go on."
- id: ontic.sentry.sent
  priority: must
  statement: "`Ontic.Jobs.SentryAsk` is saved with the question and hands it over under a fixed id, so a second try wakes nobody twice. Right before that it looks again whether the question stands, the watch is active and the assignment is the same. The message comes via `triage`, and its header says that code wrote it. The one reminder goes out at its time. When a turn read the question and ended without an answer, one line names the tool, and that line is the reminder."
- id: ontic.sentry.answered
  priority: must
  statement: "`Answers.take/4` takes one answer for each incident of a question: `have_it`, `start_agent`, `noise` or `later`. It checks the assignment and writes everything in one transaction under the link's lock. A question is used once. The same answer again gets the same outcome, and another one gets it with a line that says so. What was left out or was wrong stands in a new question with the same deadlines, and an answer with nothing right uses nothing up. An unknown field, or one of another answer, is refused with a sentence. An incident that changed since is left alone. Incidents with one cause share the ticket of one owner, named by `same_as` or the same ticket. Itself, a member, one without a ticket and a ticket of another watch are refused, and entries that go together are written together or not at all. The shared ticket has a line for each incident, also for one that joins later. The owner's answer counts the same and needs no assignment."
- id: ontic.sentry.worker
  priority: must
  statement: "`start_agent` starts one worker on the ticket of the incident, or of the owner that it shares a ticket with, here at the Home. `Ontic.Jobs.SentryStart` waits until the ticket is on the board and the board answers. The worker starts as the conversation that answered, with every rule for its starts, and that conversation hears when it is done. Without an answer there is a ticket and no worker. The start id is the same for the same answer, so a second try starts nothing. After three failures the ticket stays and the incident is asked about again, with the reason. The sweep makes a lost job again."
- id: ontic.sentry.narrow
  priority: must
  statement: "A worker on the ticket of an incident is narrow, however it was started, and so are its retry, its resume and a helper of it. It is told by the ticket and stored nowhere. It has no Sentry mount and no local read of a Sentry server, none of the owner's own servers whatever their switch says, and no tool that starts another agent or subscribes to events. That holds for its launch and for each call to Ontic's tools, whose saved version is that of every worker. Its brief says branch and pull request only, no merge, no deploy, and that strangers wrote what stands behind the link. Another worker keeps all of it. A shell on this machine is not walled off."
- id: ontic.sentry.active
  priority: must
  statement: "`Sentry.can_activate/2` says whether the shadow of a watch can end now, or why not in one sentence: it runs in shadow for three days, this machine is its Home, and this Ontic has the part that sends its questions. `Sentry.activate/3` refuses for the same reasons. Only the owner calls it, no job and no tool of an agent."
- id: ontic.sentry.clock
  priority: must
  statement: "Each link has at most one waiting job, at the next time something is due, and none when nothing is. The sweep makes a lost one again. It asks Sentry nothing. One question holds at most 12 incidents, fatal ones first, then by users and events. Urgent ones go out at most every 10 minutes and others by the link's setting, 30 minutes at first, and neither waits for the other. An incident with a live worker is not asked about. No answer brings one reminder, and then a ticket. When a time passed more than 30 minutes ago the machine slept, and each deadline gets an hour. In shadow the same rows are written, each question void from the start, and nothing is sent. In the first 24 hours after the shadow at most 5 questions that are not urgent go out."
- id: ontic.sentry.question
  priority: must
  statement: "`Ask.text/2` writes the question from its saved row alone: each incident by Sentry's own short id, with its type and file when they are known, counts, address and what Ontic found for it, then the answers there are. A title is nowhere, a pull request goes by its number, and an address that is not an issue on the host of the login is left out. A lookup that failed is a line, and then nothing is told as not found."
- id: ontic.sentry.days
  priority: must
  statement: "A link counts its states, questions, reminders, tickets and issues below the floor for each day in UTC, and a login the requests of its regular reads and the pauses Sentry asked for. An issue below the floor counts once a day. Thirty days are kept, as numbers without a title or a short id. `Sentry.tally/2` says in one sentence what the last three days came to a day."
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
    - ontic.sentry.facts
    - ontic.sentry.effects
    - ontic.sentry.ticket
    - ontic.sentry.assigned
    - ontic.sentry.sent
    - ontic.sentry.answered
    - ontic.sentry.worker
    - ontic.sentry.narrow
    - ontic.sentry.active
    - ontic.sentry.clock
    - ontic.sentry.question
    - ontic.sentry.days
    - ontic.sentry.claim
    - ontic.sentry.setup
    - ontic.sentry.subscribed
```
