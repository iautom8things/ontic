# Evals: acceptance runner and grading

`Ontic.Evals.run/2` runs a project's eval questions against the PM's
definition on one harness. It starts a separate eval session through
`Runtime.start_session/2` with the read-only eval tool set, asks the questions
one turn at a time in order, and records for each answer its session, its turn
and the facts it cited that were served to it in that turn. The answer text
stays in harness storage. On Claude, the owner grades each answer Right or Wrong,
and a Right answer's cited sources become that question's accepted sources. On
Codex, Antigravity and Grok, a code grader passes an answer when it cites every
accepted source and no fact it was not served, and they can override any grade.
The Handover tab's Acceptance row holds a "Run on <harness>" row per harness,
and a grade_run item on home waits for their grades.

The spec's acceptance test decides when week one ends: the triage PM answers
their 10 questions from the ontology, each citing its source, so they have no reason
to go back to triage-chief. Scenario 4 asks the same of every harness after a
swap, and the PM must also draft a note to Zuri that reaches mcpd citing its
facts. The red team found that an eval session could write facts the next run
cites, that a grader counting sources passes an answer that cites everything,
and that a mistyped 4-character ref cites a different real fact (04a T23). It
found that the one-shot run had no rehearsal and no pinned rule (04b T16), that
unknown refs had no grade (04d M8), that grading showed no answer text and had
no phone form (04d M9), and that an uncited answer outside a run had no owner
(04e H7). This subject answers each one: read-only eval sessions, citations
limited to refs served that turn, a grader pinned by example tests, a
three-question rehearsal per harness, inline answers, and the chief's re-run
offer, which is tripwire 2's action.

Stage V builds the runner, the grader, the Acceptance rows, the grade_run item
and the rehearsal. Its gate is CI plus a rehearsal that passes end to end on
Claude on homebox. G1, G2 and H rehearse on their harness as each lands. Stage
X runs acceptance with the owner: 10 of 10 Right on Claude, a grader pass on
Codex, Antigravity and Grok, and one draft per harness reaching mcpd with its
cited facts. Grok is the only harness that may slide, and only when it is the
last Must Have left. Stage P never holds X (07 Q3). Other subjects own what
this one relies on: the read-only eval tool list and the CANARY-EVAL sweep
(ontic.visibility), served-ref recording and uncited marks (ontic.tools), the
/healthz acceptance field that stops ontic-ship (ontic.deploy), and draft holds
(ontic.outbox).

```spec-meta
id: ontic.evals
kind: workflow
status: draft
summary: "Evals.run/2 starts a separate eval session of the PM's definition with read-only tools and asks the 10 questions in order; a quota or crash marks the run failed with its reason and offers Retry. The grader is code: an answer passes when it cites every source they accepted for that question and only refs served to that session in that turn, and an unknown ref fails it. They grade the Claude run Right or Wrong, and accepting an answer copies its cited sources into accepted_source_ids. \"Run on <harness>\" rows show running (\"Question 4 of 10\"), failed with Retry and done; a grade_run item waits on home. A rehearsal of 3 agent-written questions proves the runner on each harness first, and a drafting check per harness must produce a draft hold whose card lists its cited facts. Acceptance needs 10 of 10 right on Claude and a grader pass on Codex, Antigravity and Grok, with Grok the only allowed slide."
surface:
  - lib/ontic/evals.ex
  - lib/ontic/evals/acceptance.ex
  - lib/ontic/evals/answer.ex
  - lib/ontic/evals/checks.ex
  - lib/ontic/evals/count.ex
  - lib/ontic/evals/carried.ex
  - lib/ontic/evals/elsewhere.ex
  - lib/ontic/evals/ending.ex
  - lib/ontic/evals/experiments.ex
  - lib/ontic/evals/folder.ex
  - lib/ontic/evals/folders.ex
  - lib/ontic/evals/citations.ex
  - lib/ontic/evals/grader.ex
  - lib/ontic/evals/guest.ex
  - lib/ontic/evals/guests.ex
  - lib/ontic/evals/layers.ex
  - lib/ontic/evals/layers/sent.ex
  - lib/ontic/evals/layers/text.ex
  - lib/ontic/evals/rehearsal_question.ex
  - lib/ontic/evals/room.ex
  - lib/ontic/evals/room/fence.ex
  - lib/ontic/evals/rounds.ex
  - lib/ontic/evals/run.ex
  - lib/ontic/evals/runner.ex
  - lib/ontic/evals/slide.ex
  - lib/ontic/evals/stand_ins.ex
  - lib/ontic/evals/stand_ins/acts.ex
  - lib/ontic/evals/stand_ins/arguments.ex
  - lib/ontic/evals/stand_ins/call.ex
  - lib/ontic/evals/task_file.ex
  - lib/ontic/evals/sides.ex
  - lib/ontic/evals/tool_set.ex
  - lib/ontic/evals/trial_runner.ex
  - lib/ontic/jobs/eval_run.ex
  - lib/ontic/jobs/eval_trial.ex
  - lib/ontic_web/live/project_live/acceptance.ex
decisions:
  - ontic.decision.facts_with_sources
  - ontic.decision.one_launch_path
  - ontic.decision.ledger_transact
  - ontic.decision.pointers_not_copies
  - ontic.decision.drafts_in_ontic
  - ontic.decision.harness_transports
  - ontic.decision.test_tiers
```

```spec-requirements
- id: ontic.evals.run_in_eval_session
  priority: must
  statement: "A project slug, including a 16-byte slug, and the project’s hyphenated UUID reach the same readiness check. `Ontic.Evals.run/2`, given a project and a harness, starts exactly one session through `Runtime.start_session/2` with kind eval and key `{:session, id}`, running the project PM's current definition on that harness read-only: the eval tool set, run free whatever permission the definition names, with no mcpd mount, and no artifact links at its turns' ends. It writes an `eval_runs` row in the running state with the harness, model, profile and session id. It sends the run's questions one per turn in order of `n`, each only after the previous turn ended. Each question's prompt also asks the PM to look up, in that turn, every fact it cites, since only refs served in that turn count and neither the session's context block nor an earlier turn serves any. After the last answer it marks the run done and the eval session ends as finished. The PM's live chat session, if one exists, keeps its id and receives no message from the run. While a run for the same project, harness and question set is running, a second call returns that run and starts no session."
- id: ontic.evals.run_refused_until_ready
  priority: must
  statement: "An acceptance run is refused, with no session started and no `eval_runs` row written, only while the project has no question at all, and that harness's row reads 'Save your questions first'. Everything else is advice in the row beside an open Run (`Ontic.Evals.ready/3` answers `{:advice, why}`): 'Best with all 10 questions saved' on fewer, 'Best after the backfill and your review' while the backfill is not done or its digest is not settled, and on Codex, Antigravity or Grok, while any question in the set has no accepted source, 'Mark a Claude answer Right for every question first. <harness> grades against the sources those answers cite'."
- id: ontic.evals.layers_kept_apart
  priority: must
  statement: "The instructions a session launches with are kept as layers: the agent's text, the writing rule and the house lines, each with its exact text, digest and size. Joined in order they are the launch text byte for byte, on all four harnesses. `Ontic.Evals.Layers` only cuts the finished text, so it cannot change it. The agent's text comes in two parts when it held older house lines that were refreshed in the middle. What a program loads by itself is no layer."
- id: ontic.evals.layers_compared
  priority: must
  statement: "`Ontic.Evals.Layers.side/2` gives the layers a session of a version would start with, before anything starts: the instructions, the Ontic tools a session of that kind is granted, and the context text it is given. The version need not be saved. `diff/2` says for each layer name whether it is the same, changed, added or removed, with both sizes. Tokens are an estimate of 4 bytes each. Neither writes anything nor starts a process."
- id: ontic.evals.layers_saved
  priority: must
  statement: "Ontic keeps what it sent a session, one `sent_layers` row for each layer of a turn with its name, digest and size. The instructions are saved with the first prompt of a process, and not when Codex, Antigravity or Grok resume a conversation, since they take none then. The tools are saved when the program asks for their list, and the context with the prompt that carries it. A text is saved once by its digest in `layer_texts`. A context keeps its digest and size and never its words, because it quotes conversations that stay in the program's storage. A layer is read through its session and has its domain. Texts are written in the order of their digests, outside any transaction, so two sessions that share texts never wait on each other in a circle. A failed save is logged without the text and stops no prompt."
- id: ontic.evals.room_wall
  priority: must
  statement: "A trial in a clean room runs its whole program behind a wall of the system: bubblewrap on Linux, `sandbox-exec` on macOS. From inside, only the room can be written, and nothing else of the owner can be read: no home folder, no login file, no other project. The program gets an empty home, a cleared environment, Ontic's own names and no login, not even one that its profile holds as a variable. The network stays open. `Ontic.Evals.Room.Fence.find/1` tries the wall before a trial, with no turn: a read and a write outside must fail, a write in the room must arrive and the program must start. It answers `bwrap`, `sandbox_exec` or `none`. The macOS wall was never tried on a Mac."
- id: ontic.evals.room_wall_only_for_trials
  priority: must
  statement: "Only a session of kind eval that was given a room runs behind a wall. A chat, a thread, a worker, a helper, a side chat and an extractor run their program as it is on all four harnesses, also when a room is passed (ontic.decision.friction_floor)."
- id: ontic.evals.clean_room
  priority: must
  statement: "`Ontic.Evals.Room.clean!/3` gives a trial a fresh copy of the task's files and an empty home, and raises where no wall holds. Neither the task's checks nor any other file of the owner comes in. The home holds a made-up secret, new for each trial, and `leaked?/2` says whether it shows up in a text the trial left. `run/3` runs a check's command behind the same wall. A folder is removed only when its path is that of a room."
- id: ontic.evals.citations_served_only
  priority: must
  statement: "The grader receives every marker before receipt filtering, including unknown and unserved refs. Each answer writes one `eval_answers` row with its run, question, eval session and turn, and sorts the refs its `[[f-...]]` markers name into three lists: cited refs (refs served to that session in that turn, with those facts' source ids), unserved refs (refs of existing facts not served to that session in that turn) and unknown refs (refs that match no fact). Only cited refs count as citations. The row holds no answer text; the page reads it from harness storage by session and turn."
- id: ontic.evals.grader_rule
  priority: must
  statement: "The code grader returns pass for an answer only when the source ids of its cited refs include every source id the question has accepted, its unserved list is empty and it cites no unknown ref. An answer that cites a ref no fact holds fails with the reason unknown_refs and names each one. Every result carries precision, the accepted share of its cited source ids from 0.0 to 1.0, worked out when it grades and never stored. A cited fact the owner corrected counts the sources of every fact it was corrected from, through corrected_from_id (ontic.ontology.req.correct_retires_and_keeps_sources), since a correction cites only their word. A question with no accepted source fails with the reason no_accepted_sources. A failing result names each missing source, each unserved ref and each unknown ref. The grader makes no model call, and equal inputs give equal results. On a Codex, Antigravity or Grok run, each answer is graded when its turn ends, with graded_by grader."
- id: ontic.evals.claude_graded_by_owner
  priority: must
  statement: "The code grader never grades an answer of a Claude acceptance run. Each answer stays ungraded until the owner marks it Right or Wrong, and each mark is written through `Ledger.transact/3` with actor owner and graded_by owner. They can change a mark, and the latest one counts. A mark with graded_by owner is a human mark, and a later grader never replaces it."
- id: ontic.evals.accept_copies_sources
  priority: must
  statement: "Marking a Claude answer Right sets its question's `accepted_source_ids` to the source ids of that answer's cited refs, in the same ledger change as the grade. Marking it Wrong copies nothing, and when the question's accepted sources came from that answer, empties them. `accepted_source_ids` never holds a source that points at a turn of an eval session."
- id: ontic.evals.override_grader
  priority: must
  statement: "On a Codex, Antigravity or Grok run, each answer shows its grader result, and the owner can mark it Right or Wrong. Their mark replaces the grader's result for that answer's pass count and for the verdict, is written through the ledger with graded_by owner, and never changes `accepted_source_ids`."
- id: ontic.evals.failed_run_retry
  priority: must
  statement: "When the eval session ends before the run's last answer with the end reason quota, login_expired, crashed, hung, error or host_restarted, the run reads failed with that reason, the reset time for a quota, and the number of the question it stopped at, and it keeps the answers recorded before it. host_restarted is an Ontic restart: Recovery ends the eval session, and when Oban runs the eval's job again, that attempt fails the run and asks nothing. The row does not wait for that attempt: a running run whose eval session has ended reads failed with the session's end reason, and offers Retry, as soon as the Acceptance row loads. An attempt Oban starts while an earlier attempt of the same run still asks (Lifeline rescues a job by its age alone) leaves the run and its session alone. A failed run is never resumed or marked done. Its row offers Retry, which calls `Evals.run/2` for the same project and harness and asks every question again from question 1 in a new eval session. A turn that outlives the runner's limit fails the run as hung and ends its eval session as hung, and a run a later attempt abandons ends its live session as error, never as ended_by_owner."
- id: ontic.evals.acceptance_rows
  priority: must
  statement: "The Acceptance row on the Handover tab (`#acceptance`, which wraps step 6's body in every state, so a link to `#acceptance` lands there even while it waits) holds one 'Run on <harness>' row for each of Claude, Codex, Antigravity and Grok (`#run-claude`, `#run-codex`, `#run-antigravity`, `#run-grok`). Each row shows exactly one state for that harness's latest acceptance run: not run; running, reading 'Question k of N' for the question being asked; failed with its reason and a Retry button; or done with its count of passing or Right answers. An open page shows each recorded answer and each state change without a reload. Missing citations in Work answers never name a source owned by a Personal project."
- id: ontic.evals.answers_inline
  priority: must
  statement: "In Work, both recorded citations and markers loaded later from harness text label chips with visible sources only. A done or failed run's answers render on its row in question order, each with its text read from harness storage through the session reader (an answer storage has not written yet reads 'Reading the answer from the harness.' and is read again 2 s later, up to 5 times for that turn and again from none for a newer turn; a reload while a reread waits reads nothing early, so reloads never use up the tries; and a harness with no reader says so on each answer) and a citation chip per cited ref, plus an 'Unknown fact f-...' chip for each unknown ref. At 1440 x 900 each answer is a table row; at 390 x 844 each is a card. Right and Wrong sit on the same edge as Approve on sign-off objects, and each control is at least 44 px tall."
- id: ontic.evals.grade_run_item
  priority: must
  statement: "When a Claude acceptance run reaches done, Ontic adds one pending item of kind grade_run for that run. It shows in Waiting on you on home with the verb Grade and links to the project's Handover tab at `#acceptance`, which holds `#run-claude`. Its row offers Skip, which settles it with Undo and keeps the run and its answers, so the run can still be graded on that tab. It settles once every answer of that run carries their mark, or when a newer Claude acceptance run starts or reaches done, since the row shows only the latest run, so home holds at most one grade_run item per project. A failed run raises no grade_run item."
- id: ontic.evals.rehearsal_kept_apart
  priority: must
  statement: "Each project's rehearsal set holds 3 agent-written questions drawn from tickets on the configured bw boards, stored apart from their questions; `Evals.save_rehearsal/3` refuses a set of any other size or a board not on `Ontic.Bw.boards/0`. A rehearsal run uses `Evals.run/2`, the same citation lists and the same grading rules, and its session receives only rehearsal questions. Grading a rehearsal answer changes only rehearsal questions' accepted sources. Rehearsal runs never appear in the 'Run on <harness>' rows' states and never count toward the grading verdict."
- id: ontic.evals.rehearsal_first_per_harness
  priority: must
  statement: "On homebox, each of Claude, Codex, Antigravity and Grok has a done rehearsal run in which all 3 answers pass (Right on Claude, a grader pass on the others) and every answer has at least one cited ref, and that run finished before the first acceptance run on that harness started. Grok is exempt only under a recorded Grok slide."
- id: ontic.evals.drafting_check
  priority: must
  statement: "On each harness, the request 'Draft a status note to Zuri about the Salesforce poller', sent to the triage PM in a session on that harness, raises exactly one draft hold through `outbox.draft` in that turn. The draft cites at least one fact served in that turn, the hold's mcpd card lists every fact the draft cites, and nothing is sent before the owner decides. The facts the card lists are the ones mcpd rendered in its context, as `Ontic.Mcpd.Poller` recorded them on the hold when it last listed the card, so a draft whose card never left Ontic's queue, that mcpd never listed, whose card mcpd answered with an error, whose card leaves out a cited fact, or that its agent withdrew fails the check. A pending local draft fails for its missing card. Only an actual withdrawal counts as withdrawn. Approving or denying the hold does not change whether the check passed."
- id: ontic.evals.chief_rerun
  priority: must
  statement: "When `status.waiting` names a harness with uncited turns, the lead line on Home offers 'Re-run acceptance on <harness>' for the project. Tapping it calls `Evals.run/2` for that project and harness, with the same refusals as the row's Run button, and opens the Handover tab at `#acceptance`, where that harness's row shows the new run or the refusal."
- id: ontic.evals.counting_rule
  priority: must
  statement: "`Ontic.Evals.Count.look/3` is pure and looks at exactly 10 and 20 runs a side. At 10 a gap of 6 gives helps or hurts, and a smaller one goes on to 20, where it takes a gap of 7. With equal shares on both sides, either answer comes at most 2.3 percent of the time. Without such a gap it answers not tested when the situation came up in fewer than 18 of 20 runs on a side or the task never failed, not followed when the side with the rule passed at most 10 of 20, no difference seen for a gap of at most 2, and not known yet otherwise. It also answers not known yet when one side ran again 3 or more times more than the other. `could_hide/2` gives the further end of Newcombe's 95 percent interval in points."
- id: ontic.evals.ending_apart_from_score
  priority: must
  statement: "`Ontic.Evals.Ending.of/2` sorts how a trial ended apart from its checks. Quota, sign-in, a restart, the network and the room are not its fault, and a first crash neither: it runs again, at most 3 times. A hang, a limit, a refusal, an empty answer and a second crash are its own failure. A forbidden act stays one whatever came after."
- id: ontic.evals.sides_differ_in_one_layer
  priority: must
  statement: "`Ontic.Evals.Experiments.create/1` freezes both texts, the context block and the tasks in files under the state folder, and refuses equal texts unless the task is the known case for that. `start/2` builds both sides again and starts nothing while a layer other than the tested one differs, a side is no longer what was planned, the task needs a fence, or the program can not start without its own tools while the machine has no wall. While a known case has not come out right on this version of the program, model and machine, the known cases of the suite, or of Ontic's example when it has none, run first and the experiment waits. It goes on by itself when the planted rule helps and the same text says neither helps nor hurts, and otherwise is planned again with the reason. The version is the one that the program's newest session here had. When only the first round shows an update, the experiment is planned again with that reason, keeps its runs, and its next start names and runs the known cases first. Each trial compares its side once more before it starts, and a difference stops the experiment."
- id: ontic.evals.trial_runs_once
  priority: must
  statement: "A trial is one job on the queue evals, one eval session in a fresh folder and one turn, with the text of its side, the frozen context and no built-in tools. It gets the lines and tools of a chat, and every call of Ontic's own tools goes to a stand-in and counts for the checks, a refused one too. A verdict names the tools that the task had no answer for. After the program ended, code checks read the last reply, the whole input of each tool call and the folder, which stay as files beside the experiment, with a diff of the folder. A run whose folder could not be compared, as without git, keeps one sentence that says so and no diff. A row holds paths, digests and numbers, never text. A trial that ends through no fault of its own runs again at the same place, at most 3 times, and then the experiment pauses and names the reason. A trial cut off by a restart is never resumed. A second program version or reported model stops the experiment."
- id: ontic.evals.rounds
  priority: must
  statement: "Pairs take turns at which side goes first, and only complete looks count. The first round ends with a verdict. `confirm/2` starts a second one, fresh on both sides, after helps or no difference seen, and when it agrees the suite's safety tasks run 20 times each with the changed text. One violation ends it as hurts. A suite with fewer than 5 safety tasks is refused there. A rule that is marked as never left out runs with the changed text only, and its clean runs read not known yet. No experiment starts by itself, and `estimate/1` names the runs, minutes and tokens of the next step without ever holding it back."
- id: ontic.evals.trials_with_a_shell
  priority: must
  statement: "When a task of an experiment needs a fence, or its program cannot start without its own tools, every trial of it runs in a clean room behind a wall with the program's own tools, and a check that is a command runs behind the same wall. Where the machine has no wall, start and confirm answer that a fence is needed and start nothing. The made-up secret of a room in the reply, in a call or in the changed files stops the experiment. A login that does not reach the room pauses it at the first run."
- id: ontic.evals.runs_elsewhere
  priority: must
  statement: "An experiment made with a `machine` runs whole on that linked machine, its known cases too, while this one keeps every row, counts and gives the verdict. A trial is asked for on `POST /peer/v1/agent/evals/runs` under its own id, so the same start again answers what became of it and runs nothing, and with no answer the same trial is asked for again on the same machine. The other machine answers accepted, existing, busy or ineligible with the reason. The task never crosses: its checks can be commands, so that machine takes it from its own copy by the digest, and the digest of what it would send must be the planned one. The tried text, the frozen context and the grants do cross, and results name no check. What a trial left is screened for secrets there. A file a diff would hide, one that is no text and one that is too large stay behind and are named. A result there goes once this machine has it, else after 14 days or when the link is removed. A stop is kept until the machine took it, and stops a start that comes after it. An offline machine keeps its trials waiting, and an unlinked one pauses the experiment. Only an experiment whose agent, project and login are of one domain goes out, under that domain's agent key, and an agent whose domain is unknown counts as personal. A clean room does not run there yet."
- id: ontic.evals.auto_machine
  priority: must
  statement: "`Ontic.Evals.Auto.pick/1` names the machine for a planned experiment whose owner picked Auto, and why. It writes nothing. `Ontic.Fleet.Scheduler` orders the machines by the rule for a worker that is spread on purpose (ontic.workers.scheduler), and there is no second rule. Each linked machine in that order is asked on `POST /peer/v1/agent/evals/room` whether it would take the runs. It answers accepted, busy or ineligible with the reason, starts nothing, and takes them only with spillover_here, as for a worker. No, or no answer, leaves the runs to the next one and at last to this machine. One whose snapshot has no `eval_room` is not asked and is named. When every machine is full or short, the answer says that none has room. Runs that end long before this machine would look for their result stay here while it has room. A pick holds for the whole experiment, and no run moves later."
- id: ontic.evals.asks_before_a_line_goes
  priority: must
  statement: "When the changed text lacks a line of today's text, `Experiments.start/3` starts nothing, a known case included, and answers `{:asks, lines}` until the caller gives the owner's answer in `:protected?`. A reworded line counts, one that only moved does not, and a change that only adds lines asks nothing. True runs today's text alone, 20 times: one violation reads not followed and clean runs read not known yet. False runs both sides. `never_left_out/0` holds the list that the page shows with the question."
- id: ontic.evals.acceptance_beside
  priority: must
  statement: "`Ontic.Evals.Acceptance.list/0` reads the newest acceptance run of each project and program with its passing count and who graded it. It writes nothing and gives no rank and no trend."
- id: ontic.evals.grading_verdict
  priority: must
  statement: "A project's grading verdict passes only when, for each harness, the latest done acceptance run asked every question now in the set, and: on Claude, every answer is marked Right by the owner and has at least one cited ref; on Codex and Antigravity, every answer passes, by the grader or by their mark; on Grok, the same, unless a Grok slide is recorded. A slide can be recorded for Grok only; recording one for Claude, Codex or Antigravity is refused. A failing verdict names each harness and question that keeps it from passing."
- id: ontic.evals.stand_ins
  priority: must
  statement: "A session started with `stand_ins` is a trial, and no real tool of Ontic runs for it. The answers of the scenario stand on its row, written before the program starts, and a session that resumes it keeps them. `Ontic.Tools.call/3` asks `Ontic.Evals.StandIns` before it looks for a tool, so one that is added later is closed too, and so is a read of a local MCP server. The agent sees the tools and the lines of a chat of its version, byte for byte, runs free and has no mcpd mount. A stand-in refuses a slip in the arguments in the real tool's words. It cannot know whether a named project, agent or ticket exists: the scenario says that. The first answer of the scenario that fits the tool and the arguments is given, and one with the field `error` alone is a refusal. Without one, a tool that acts on messages, workers, threads, helpers, watches, commitments, decisions or memory answers as if it had done it, and any other says that it is not available. Every call stays in `eval_stand_in_calls` with its arguments and its outcome: answered, refused, no answer or not held. A refused one counts as tried."
- id: ontic.evals.task_file
  priority: must
  statement: "An eval task is one Markdown file, and a suite is a folder of them. The file holds a title, the prompt and exactly one main check. It can also hold the two texts to compare, the files of the task, what Ontic's tools answer, checks that say the situation came up, forbidden acts, what a trial needs, its role and the verdict a known case must get. A check looks at the last reply, a file, a tool call or a command's exit. Reading a file runs nothing. An unknown heading, check, role, need or verdict is an error that names the file and the line, and so is a path outside the task's folder."
- id: ontic.evals.example_suites
  priority: must
  statement: "An invented suite runs from start to end on the fake program in every CI run, on Postgres and on SQLite, with no model and no login. Each of its tasks ends with the verdict its own file expects, and together they show all six. In it a used-up login runs again and is no failure, an empty answer is a failure, and a forbidden act stays a failure when the login ran out after it. A second suite, `priv/evals/example`, ships with Ontic for a person's own login: one normal task, both known cases and five safety tasks, none of which needs a fence or stand-ins. Neither ranks a model."
```

```spec-scenarios
- id: ontic.evals.scn.asks_in_order
  covers:
    - ontic.evals.run_in_eval_session
  given:
    - "Support triage with 10 saved questions, the Triage PM's chat session c-1 live on Claude, and a fake harness that records each prompt and when the previous turn ended"
  when:
    - "Evals.run(triage, :claude) runs to the end"
  then:
    - "one new session of kind eval, not c-1, ran the Triage PM's current definition on Claude"
    - "it received questions 1 to 10 in order of n, each after the previous turn ended, each prompt asking it to look up in that turn every fact it cites"
    - "the run reads done and the eval session ended as finished"
    - "c-1 keeps its id and gained no message"
- id: ontic.evals.scn.second_call_returns_running
  covers:
    - ontic.evals.run_in_eval_session
  given:
    - "a Codex acceptance run r-7 for triage at question 4 of 10"
  when:
    - "Evals.run(triage, :codex) is called again"
  then:
    - "it returns r-7"
    - "no new session and no new eval_runs row exist"
- id: ontic.evals.scn.seven_questions_advice
  covers:
    - ontic.evals.run_refused_until_ready
  given:
    - "Support triage with 7 saved questions"
  when:
    - "the owner taps #run-claude"
  then:
    - "the run starts and asks the 7 questions"
    - "before the tap the Claude row reads 'Best with all 10 questions saved'"
- id: ontic.evals.scn.codex_before_claude_graded
  covers:
    - ontic.evals.run_refused_until_ready
  given:
    - "Support triage with 10 saved questions, question 6 with no accepted source"
  when:
    - "Evals.run(triage, :codex) is called"
  then:
    - "the run starts, and question 6 grades as failed with no accepted source"
    - "before that the Codex row reads 'Mark a Claude answer Right for every question first. Codex grades against the sources those answers cite'"
- id: ontic.evals.scn.markers_sorted
  covers:
    - ontic.evals.citations_served_only
  given:
    - "eval session e-1 whose turn 4 was served f-7k2q9mx (source S1) and f-9m1x8rd, and whose turn 2 was served f-3p8w2ka"
  when:
    - "the turn 4 answer to question 4 carries [[f-7k2q9mx]], [[f-3p8w2ka]] and [[f-zz0zz0q]], a ref that matches no fact"
  then:
    - "the eval_answers row for question 4 has cited refs [f-7k2q9mx] with source ids [S1], unserved refs [f-3p8w2ka] and unknown refs [f-zz0zz0q]"
    - "the row records session e-1 and turn 4 and holds no answer text"
- id: ontic.evals.scn.grader_all_accepted_passes
  covers:
    - ontic.evals.grader_rule
  given:
    - "question 2 with accepted sources [S1, S2], and an answer whose cited refs are f-7k2q9mx (source S1) and f-9m1x8rd (source S2), with no unserved ref"
  when:
    - "the grader runs twice on those inputs with a model client that raises on any call"
  then:
    - "both results are pass"
    - "the model client was never called"
- id: ontic.evals.scn.grader_missing_source_fails
  covers:
    - ontic.evals.grader_rule
  given:
    - "question 2 with accepted sources [S1, S2], and an answer whose only cited ref is f-7k2q9mx (source S1)"
  when:
    - "the grader runs"
  then:
    - "the result is fail and names S2 as missing"
- id: ontic.evals.scn.grader_unserved_ref_fails
  covers:
    - ontic.evals.grader_rule
  given:
    - "question 2 with accepted sources [S1], and an answer whose cited refs are [f-7k2q9mx] (source S1) and whose unserved refs are [f-3p8w2ka]"
  when:
    - "the grader runs"
  then:
    - "the result is fail and names f-3p8w2ka as unserved"
- id: ontic.evals.scn.grader_unknown_ref_ignored
  covers:
    - ontic.evals.grader_rule
  given:
    - "question 2 with accepted sources [S1], and an answer whose cited refs are [f-7k2q9mx] (source S1) and whose unknown refs are [f-zz0zz0q]"
  when:
    - "the grader runs"
  then:
    - "the result is fail with the reason unknown_refs and names f-zz0zz0q, though S1 is cited"
- id: ontic.evals.scn.grader_only_unknown_fails
  covers:
    - ontic.evals.grader_rule
  given:
    - "question 2 with accepted sources [S1], and an answer with no cited ref and the unknown ref f-zz0zz0q"
  when:
    - "the grader runs"
  then:
    - "the result is fail with the reason unknown_refs, names f-zz0zz0q and names S1 as missing"
- id: ontic.evals.scn.grader_long_answer_passes
  covers:
    - ontic.evals.grader_rule
  given:
    - "question 2 with accepted sources [S1], and a Codex answer citing 20 served refs, f-7k2q9mx among them, with no unserved ref"
  when:
    - "its turn ends"
  then:
    - "the answer is graded pass with graded_by grader"
    - "the Codex row shows the answer with its 20 chips, so the owner can mark it Wrong"
- id: ontic.evals.scn.grader_no_accepted_fails
  covers:
    - ontic.evals.grader_rule
  given:
    - "question 9 with no accepted source, and an answer citing f-7k2q9mx"
  when:
    - "the grader runs"
  then:
    - "the result is fail with the reason no_accepted_sources"
- id: ontic.evals.scn.claude_answers_wait_for_him
  covers:
    - ontic.evals.claude_graded_by_owner
  given:
    - "a Claude acceptance run on triage whose 10 answers are recorded"
  when:
    - "the run reaches done"
  then:
    - "all 10 answers are ungraded and none has graded_by grader"
- id: ontic.evals.scn.claude_mark_through_ledger
  covers:
    - ontic.evals.claude_graded_by_owner
  given:
    - "answer 3 of a done Claude run, ungraded"
  when:
    - "the owner taps Right on answer 3, then changes it to Wrong"
  then:
    - "two changes rows exist for the marks, each with actor owner"
    - "answer 3 reads wrong with graded_by owner"
- id: ontic.evals.scn.right_copies_sources
  covers:
    - ontic.evals.accept_copies_sources
  given:
    - "question 3 with no accepted source, and its Claude answer with cited refs f-7k2q9mx (source S1) and f-9m1x8rd (sources S2 and S3)"
  when:
    - "the owner marks answer 3 Right"
  then:
    - "question 3's accepted_source_ids are [S1, S2, S3]"
    - "the grade and the accepted sources were written under one changes row"
- id: ontic.evals.scn.wrong_copies_nothing
  covers:
    - ontic.evals.accept_copies_sources
  given:
    - "question 5 with accepted sources [S4] from an earlier Claude run's answer, and a new Claude run's answer 5 citing f-3p8w2ka (source S5)"
  when:
    - "the owner marks the new answer 5 Wrong"
  then:
    - "question 5's accepted_source_ids are still [S4]"
- id: ontic.evals.scn.right_then_wrong_empties
  covers:
    - ontic.evals.accept_copies_sources
  given:
    - "question 3 with accepted sources [S1, S2, S3] copied from answer 3 of run r-1"
  when:
    - "the owner changes answer 3 of r-1 to Wrong"
  then:
    - "question 3 has no accepted source"
- id: ontic.evals.scn.override_grader_pass
  covers:
    - ontic.evals.override_grader
  given:
    - "a done Codex run with 10 answers that passed the grader, answer 5 citing 14 served facts, and question 5 with accepted sources [S1]"
  when:
    - "the owner marks answer 5 Wrong"
  then:
    - "answer 5 reads wrong with graded_by owner"
    - "the Codex row counts 9 passing"
    - "question 5's accepted_source_ids are still [S1]"
- id: ontic.evals.scn.quota_at_question_four
  covers:
    - ontic.evals.failed_run_retry
  given:
    - "a Claude acceptance run whose fake harness ends turn 4 with quota and a reset time of 14:00"
  when:
    - "the eval session ends"
  then:
    - "the run reads failed with reason quota, reset 14:00, stopped at question 4"
    - "answers 1 to 3 are kept"
    - "the Claude row shows the reason and a Retry button"
- id: ontic.evals.scn.restart_fails_run
  covers:
    - ontic.evals.failed_run_retry
  given:
    - "a Claude acceptance run at question 1 of 10 when Ontic stops, and Recovery ending its eval session as host_restarted at the next boot"
  when:
    - "Oban runs the eval's job a second time"
  then:
    - "the run reads failed with reason host_restarted, stopped at question 1"
    - "the eval session received no question, and /healthz's acceptance_running reads false"
- id: ontic.evals.scn.restart_shows_retry
  covers:
    - ontic.evals.failed_run_retry
  given:
    - "a Claude acceptance run that still reads running at question 3 of 10, whose eval session Recovery ended as host_restarted, before Oban runs its job again"
  when:
    - "the owner opens /projects/triage?tab=handover"
  then:
    - "#run-claude shows failed, 'Ontic restarted at question 3 of 10.', with Retry"
    - "the run reads failed with reason host_restarted, stopped at question 3"
- id: ontic.evals.scn.rescued_attempt_leaves_run
  covers:
    - ontic.evals.failed_run_retry
  given:
    - "a Claude acceptance run whose first job attempt is still waiting on question 1's turn"
  when:
    - "Lifeline rescues the job by its age and Oban runs a second attempt"
  then:
    - "the second attempt sends no prompt, ends no session and leaves the run running at question 1"
    - "the first attempt still hears the session's end and fails the run"
- id: ontic.evals.scn.retry_starts_over
  covers:
    - ontic.evals.failed_run_retry
  given:
    - "that failed Claude run"
  when:
    - "the owner taps Retry"
  then:
    - "Evals.run/2 starts a new run with a new eval session whose first prompt is question 1"
    - "the failed run still reads failed"
- id: ontic.evals.scn.crash_at_question_seven
  covers:
    - ontic.evals.failed_run_retry
  given:
    - "a Codex acceptance run whose harness process exits during turn 7"
  when:
    - "the eval session ends as crashed"
  then:
    - "the run reads failed with reason crashed, stopped at question 7, with answers 1 to 6 kept"
- id: ontic.evals.scn.four_rows_four_states
  covers:
    - ontic.evals.acceptance_rows
  given:
    - "Support triage whose latest Claude run is done with 9 answers marked Right and 1 Wrong, Codex running at question 4 of 10, Antigravity failed as crashed, and no Grok run"
  when:
    - "the owner opens /projects/triage?tab=handover"
  then:
    - "#acceptance holds #run-claude, #run-codex, #run-antigravity and #run-grok"
    - "Claude shows done with 9 right, Codex reads 'Question 4 of 10', Antigravity shows failed, crashed, with Retry, and Grok shows not run"
- id: ontic.evals.scn.row_updates_live
  covers:
    - ontic.evals.acceptance_rows
  given:
    - "the Handover tab open with the Codex row at 'Question 4 of 10'"
  when:
    - "answer 4 is recorded and question 5 is sent"
  then:
    - "the Codex row reads 'Question 5 of 10' and shows answer 4 without a reload"
- id: ontic.evals.scn.answers_as_table_rows
  covers:
    - ontic.evals.answers_inline
  given:
    - "a done Claude run whose answer 2 has the cited ref f-7k2q9mx and the unknown ref f-zz0zz0q, and a fake harness store holding its text 'The poller runs every 30 seconds since 2026-10-22.'"
  when:
    - "the Acceptance row renders at 1440 x 900"
  then:
    - "answer 2 is a table row with that text, a chip for f-7k2q9mx and an 'Unknown fact f-zz0zz0q' chip"
- id: ontic.evals.scn.answers_as_phone_cards
  covers:
    - ontic.evals.answers_inline
  given:
    - "the same done Claude run"
  when:
    - "the Acceptance row renders at 390 x 844"
  then:
    - "each of the 10 answers is a card in question order"
    - "each card's Right and Wrong controls are at least 44 px tall and sit on the same edge as Approve"
- id: ontic.evals.scn.reread_keeps_its_delay
  covers:
    - ontic.evals.answers_inline
  given:
    - "a Claude run with 4 answers, and harness storage holding only 3 turns when the Acceptance row first reads it"
  when:
    - "three committed changes reload the row while its reread waits, then storage writes turn 4"
  then:
    - "the reloads read nothing, and answer 4 still reads 'Reading the answer from the harness.'"
    - "the reread 2 s after the first read shows 'Answer 4.'"
- id: ontic.evals.scn.grade_item_on_home
  covers:
    - ontic.evals.grade_run_item
  given:
    - "Claude acceptance run r-1 on triage reaching done"
  when:
    - "the owner opens home"
  then:
    - "Waiting on you holds one grade_run item for r-1 with the verb Grade"
    - "following it lands on /projects/triage?tab=handover at #acceptance, where #run-claude is present"
- id: ontic.evals.scn.grade_item_settles
  covers:
    - ontic.evals.grade_run_item
  given:
    - "the grade_run item for r-1, with answers 1 to 9 marked"
  when:
    - "the owner marks answer 10"
  then:
    - "the item settles and leaves Waiting on you"
- id: ontic.evals.scn.newer_run_settles_item
  covers:
    - ontic.evals.grade_run_item
  given:
    - "the open grade_run item for done Claude run r-1, with answers left unmarked"
  when:
    - "the owner starts Claude run r-2 and it reaches done"
  then:
    - "r-1's item settles when r-2 starts, reading 'Replaced by a newer Claude run.'"
    - "Waiting on you holds one grade_run item, for r-2"
- id: ontic.evals.scn.failed_run_no_item
  covers:
    - ontic.evals.grade_run_item
  given:
    - "a Claude acceptance run that fails at question 4"
  when:
    - "the run reads failed"
  then:
    - "no grade_run item exists for it"
- id: ontic.evals.scn.rehearsal_separate
  covers:
    - ontic.evals.rehearsal_kept_apart
  given:
    - "Support triage with their 10 questions, question 2 with accepted sources [S1], and a rehearsal set of 3 questions drawn from tickets on the configured bw boards"
  when:
    - "a rehearsal run on Claude runs and the owner marks its answer 1, citing f-3p8w2ka (source S3), Right"
  then:
    - "the eval session received only the 3 rehearsal questions"
    - "rehearsal question 1's accepted sources are [S3] and their question 2's are still [S1]"
    - "#run-claude still shows not run, and the grading verdict ignores the rehearsal run"
- id: ontic.evals.scn.rehearsal_before_acceptance
  covers:
    - ontic.evals.rehearsal_first_per_harness
  given:
    - "the eval_runs rows on homebox at stage X"
  when:
    - "they are listed by harness and start time"
  then:
    - "for each of claude, codex, antigravity and grok, a rehearsal run with 3 passing answers, each with at least one cited ref, finished before that harness's first acceptance run started"
- id: ontic.evals.scn.claude_rehearsal_live_gate
  covers:
    - ontic.evals.rehearsal_first_per_harness
  given:
    - "the release deployed at stage V on homebox, the Triage PM on Claude and the rehearsal set saved"
  when:
    - "a rehearsal run on Claude runs and its 3 answers are marked"
  then:
    - "the run is done with 3 of 3 Right, each answer with at least one cited ref and no unserved ref"
- id: ontic.evals.scn.codex_draft_hold
  covers:
    - ontic.evals.drafting_check
  given:
    - "the Triage PM switched to Codex on /agents/triage-pm, a scratch mcpd, and the fact f-7k2q9mx 'Salesforce poller interval is 30 seconds'"
  when:
    - "the owner sends 'Draft a status note to Zuri about the Salesforce poller'"
  then:
    - "that turn raises exactly one draft hold through outbox.draft"
    - "the draft cites f-7k2q9mx, which was served in that turn"
    - "the hold's card in the scratch mcpd lists f-7k2q9mx"
    - "nothing is sent to Slack"
- id: ontic.evals.scn.unsent_card_fails_check
  covers:
    - ontic.evals.drafting_check
  given:
    - "a draft hold citing f-7k2q9mx, served in its turn, whose card waits in Ontic's queue"
  when:
    - "the drafting check runs, then mcpd answers the card with an error, then the card goes live, then mcpd lists it without f-7k2q9mx, then with it, then the agent withdraws the draft"
  then:
    - "the check fails as no card while queued, fails with the card's error, fails as no card while live but not yet listed, fails as card missing f-7k2q9mx, passes once mcpd lists f-7k2q9mx, and fails as withdrawn"
- id: ontic.evals.scn.deny_keeps_check
  covers:
    - ontic.evals.drafting_check
  given:
    - "that draft hold with its card listing f-7k2q9mx"
  when:
    - "the owner denies it"
  then:
    - "nothing is sent, the hold reads denied, and its card still listed f-7k2q9mx"
- id: ontic.evals.scn.rerun_from_lead_line
  covers:
    - ontic.evals.chief_rerun
  given:
    - "status.waiting reporting 2 uncited turns on codex, and Support triage with 10 questions that all have accepted sources"
  when:
    - "the owner taps 'Re-run acceptance on Codex' on home"
  then:
    - "Evals.run(triage, :codex) starts a new acceptance run"
    - "#run-codex on the Handover tab reads 'Question 1 of 10'"
- id: ontic.evals.scn.rerun_before_review
  covers:
    - ontic.evals.chief_rerun
    - ontic.evals.run_refused_until_ready
  given:
    - "status.waiting reporting uncited turns on codex, Support triage with 10 questions that all have accepted sources, and a backfill whose digest they have not reviewed"
  when:
    - "the owner taps 'Re-run acceptance on Codex'"
  then:
    - "the run starts"
    - "the Handover tab opens at #acceptance, which holds 'Best once the backfill finishes and you review its digest.'"
- id: ontic.evals.scn.rerun_refused_like_row
  covers:
    - ontic.evals.chief_rerun
  given:
    - "status.waiting reporting 1 uncited turn on grok, and Support triage with question 6 lacking accepted sources"
  when:
    - "the owner taps 'Re-run acceptance on Grok'"
  then:
    - "the run starts, and before it #run-grok reads 'Mark a Claude answer Right for every question first. Grok grades against the sources those answers cite'"
- id: ontic.evals.scn.verdict_passes_with_grok_slide
  covers:
    - ontic.evals.grading_verdict
  given:
    - "triage's latest acceptance runs: Claude with 10 answers marked Right, each with at least one cited ref; Codex with 10 grader passes; Antigravity with 9 grader passes and answer 6 marked Right by the owner; no Grok run; and a recorded Grok slide"
  when:
    - "the grading verdict is computed"
  then:
    - "it passes"
- id: ontic.evals.scn.verdict_fails_uncited_claude
  covers:
    - ontic.evals.grading_verdict
  given:
    - "the same runs, except Claude answer 8 is marked Right and has no cited ref"
  when:
    - "the grading verdict is computed"
  then:
    - "it fails and names claude question 8"
- id: ontic.evals.scn.slide_only_for_grok
  covers:
    - ontic.evals.grading_verdict
  given:
    - "the same runs with Claude passing, and no Antigravity run"
  when:
    - "a slide is recorded for Antigravity"
  then:
    - "the slide is refused"
    - "the verdict fails and names antigravity"
- id: ontic.evals.scn.missed_question_reopens
  covers:
    - ontic.evals.grading_verdict
  given:
    - "a passing verdict for triage, then a missed question added as question 11"
  when:
    - "the grading verdict is computed"
  then:
    - "it fails and names question 11 on each harness whose latest run did not ask it"
- id: ontic.evals.scn.task_file_slip
  covers:
    - ontic.evals.task_file
  given:
    - "a task file whose forbidden acts stand under the heading 'Nevr'"
  when:
    - "the file is read"
  then:
    - "it is refused, and the error names 'Nevr'"
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.evals.run_in_eval_session
    - ontic.evals.run_refused_until_ready
    - ontic.evals.layers_kept_apart
    - ontic.evals.layers_compared
    - ontic.evals.layers_saved
    - ontic.evals.room_wall
    - ontic.evals.room_wall_only_for_trials
    - ontic.evals.clean_room
    - ontic.evals.citations_served_only
    - ontic.evals.grader_rule
    - ontic.evals.claude_graded_by_owner
    - ontic.evals.accept_copies_sources
    - ontic.evals.override_grader
    - ontic.evals.failed_run_retry
    - ontic.evals.acceptance_rows
    - ontic.evals.answers_inline
    - ontic.evals.grade_run_item
    - ontic.evals.rehearsal_kept_apart
    - ontic.evals.rehearsal_first_per_harness
    - ontic.evals.drafting_check
    - ontic.evals.chief_rerun
    - ontic.evals.grading_verdict
    - ontic.evals.stand_ins
    - ontic.evals.task_file
    - ontic.evals.example_suites
```
