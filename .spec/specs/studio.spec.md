# The Studio

The page /evals shows what the owner's experiments found, and Evals in the bar, its row in More and the button Try a change on an agent's page lead there. It reads what `Ontic.Evals.Experiments` keeps and decides nothing: counts and verdicts are those of ontic.evals.

```spec-meta
id: ontic.studio
kind: workflow
status: draft
summary: "OnticWeb.StudioLive lists the experiments, shows each run of one as a mark and opens two runs beside each other. OnticWeb.Studio.Source reads them, and OnticWeb.Studio works out ranges, moves and where two runs part, with no query and no clock."
surface:
  - lib/ontic_web/live/studio_live.ex
  - lib/ontic_web/components/studio_components.ex
  - lib/ontic_web/studio.ex
  - lib/ontic_web/studio/pages.ex
  - lib/ontic_web/linked_evals.ex
  - lib/ontic_web/linked_judges.ex
  - lib/ontic_web/peer/studio_controller.ex
  - lib/ontic_web/studio/source.ex
  - lib/ontic_web/studio/trends.ex
  - lib/ontic_web/components/studio_trends.ex
decisions:
  - ontic.decision.evals
  - ontic.decision.test_tiers
```

```spec-requirements
- id: ontic.studio.results
  priority: must
  statement: "/evals lists the owner's experiments, and the bar and More lead to it. The two questions, in your setup and clean room, stand in lists of their own and never in one table, and a question with nothing to show has no tab. An experiment shows its verdict in one of the six words, the counts of both sides and the range the real effect likely lies in, then each run as a mark by side and pair. A switch shows either the score or how the runs ended, never both in one mark. A trial that ended through no fault of its own shows as a place that waits, and the last start at a place counts. The open experiment follows its trials as they end, and so does the list. A pair opens at its own address with both runs' steps, texts, calls and files beside each other, says where their steps first differ, and shows no times when the two ran on different machines."
- id: ontic.studio.trends
  priority: must
  statement: "Over time shows what each agent did on each task with its own saved instructions, a card for each task of an agent, since a test runs one task and other tasks do not compare. Each point is a test: how many of today's runs passed, of both rounds, under it the model that answered and the version whose save brought the text. A text that was only tried, a known case and a rule that is never left out make no point, and neither does a test whose first round still runs. A line joins the tests with 10 runs or more, shows where each rate likely lies and marks a move beyond chance alone. It breaks where the task's file or its main check changed. An upright mark stands where the model, the instructions or the task changed. A test with fewer runs is a hollow point with its count, on no line, and a card without a line says what it takes and how many tests there are. The last 5 tests are drawn and a table has all of them. A point opens its test."
- id: ontic.studio.start
  priority: must
  statement: "Try a change under an agent's instructions opens /evals/new, and an unsaved edit hides it. /evals/new writes a change to an agent's text from the text it has now and the tasks of the owner's folders, Ontic's example last, and shows what differs. A task that brings its own two texts fills both unless the owner typed. The plan is written without a run. Before a start a sheet shows both texts, the most runs with the known cases that go first, and minutes and tokens or that they are not known yet. Only the owner's tap starts the first round, and a tap of its own the second one with the safety tasks. When the task's folder has fewer than 5 safety tasks, the first sheet says that no second round can follow. A refused start says what is missing and leaves the plan as it was. A running experiment offers Stop, and a paused or stopped one Go on. A broken safety task turns the verdict to Hurts and names the task, whatever the rounds counted."
- id: ontic.studio.machine
  priority: must
  statement: "While a machine is linked, the sheet before the first start offers this machine and each linked one that can take the runs, by name. Below them it says why each other one cannot. A pick moves the whole plan there, the known cases too, and the numbers follow. It starts nothing. Once an experiment started its machine stays. The page names the other machine while it runs and with the result, and a pair names the files that stayed there and why."
- id: ontic.studio.asks
  priority: must
  statement: "When the new text lacks a line of today's text, the sheet before the start shows the lines that go and the rules that are never left out, and asks once whether one of them is such a rule. Nothing is picked before, there is no start button until the owner answered, and a start without an answer is refused. Yes shows the numbers for today's text alone and starts only that. A change that only adds lines asks nothing."
- id: ontic.studio.folders
  priority: must
  statement: "The owner adds a folder of tasks by its whole path on /evals/new. It belongs to the domain of the agent on that page and is offered to that domain's agents alone, and a plan with a task from any other folder is refused. Ontic keeps the path and the domain and changes no file in it. A folder with a file that cannot be read, or with no task, is refused with the file and the line where there is one, and saves nothing. The folder is read again each time the page opens, and one that no longer reads says why in the list. Taking a folder off the list deletes no file and no experiment."
- id: ontic.studio.judges
  priority: must
  statement: "A pair of a round shows each judge that Ontic can run without tools apart from the others, with its last opinion on these two runs or why it has none. No opinion is added up, and none stands near a count or a verdict. A judge that has not passed its test offers the test with its 40 runs and is not asked. The others are asked by the owner's tap alone, with the number of runs on the button. The page goes on while a judge reads, and a judge that cannot answer says why."
- id: ontic.studio.linked
  priority: must
  statement: "/evals has a choice of the machine at its top while machines are linked. /instances/:instance/evals shows what another one has on the same pages: the list, Over time, an experiment and a pair with its steps, texts, files and judges. The page is read from that machine when it opens (`OnticWeb.LinkedEvals`, `GET /peer/v1/operator/experiments`) and is not kept here. A made-up tap does nothing. Judges are asked as ontic.studio.linked_judges says. Runs start and stop there as ontic.studio.linked_runs says, and where they cannot, one line names the machine where that is done. The card on Home of a part that a sweep there would take out links each task to its runs. A link with both domains reads every experiment. A link for one domain reads those on agents of its domain, none without an agent and none of a project of the other domain, also one the owner opened to it, with no word that there are more. Over such a link a judge on a login of the other domain is left out, and so is why an experiment on such a login stopped. A test names every key of the pages that cross, so a change of them raises the number of their shape. A machine out of reach, one whose Ontic does not answer this yet (capabilities.experiments) and one whose pages have another shape each say so."
- id: ontic.studio.linked_runs
  priority: must
  statement: "The page of an experiment on a linked machine starts, confirms, stops and continues its runs there, and picks the machine that they go to, with the sheet and the question of the page here. Runs spend a login of that machine, so the button that starts or continues them names the machine they go to and the login (Start up to 40 runs on annex with Claude acme). A tap goes there once with the owner's key (`POST /peer/v1/operator/experiments`) and names the step and the machine that the page showed. When the runs go to another machine meanwhile, or the experiment stands in another way, nothing starts, the page says why and reads the experiment again. A step fits one status alone, so one that arrives twice starts nothing more. While runs go on the page reads them again every 5 seconds, and keeps what it shows while that machine does not answer. Only a link that sees the whole machine gets any of this (`OnticWeb.Peer.WholeMachine`), and its answer alone names the login (`acts`). Without that, as over a link for one domain or from an older Ontic, the page is to read. No tool of an agent holds it."
- id: ontic.studio.linked_judges
  priority: must
  statement: "The judges of a pair on a linked machine take their test and are asked there, from the page of ontic.studio.judges. They spend logins of that machine, so each button names the machine and the logins (Ask on annex with Claude acme and Codex acme, 4 short runs). A tap goes there once with the owner's key and names the pair and the logins that the page showed. When the judges or their logins changed meanwhile, nothing is asked. That machine starts them and answers at once, since they take minutes (`OnticWeb.LinkedJudges`). One tap runs there at a time: the same one again starts nothing more, and another one is told to wait. The page asks again every 5 seconds until they are done, and keeps what it shows while that machine does not answer. Why they gave no answer stands on the page that waited. Only a link that manages the whole machine and sees both domains gets any of this, and its answer alone names the logins (`acts`). Without that, as over a link for one domain or from an older Ontic, what the judges said is to read. No tool of an agent holds it."
- id: ontic.studio.linked_change
  priority: must
  statement: "The page of an agent on a linked machine has Try a change under its instructions while that machine says capabilities.eval_changes. It opens /instances/:instance/evals/new, the page of ontic.studio.start with that agent's text, the tasks there and the owner's folders there. Next writes the plan on that machine and opens its page there, where the owner starts it (ontic.studio.linked_runs). Folders are added to and taken off the list of that machine. What the owner typed stays through a refusal. The form stands in the first draw, to read until that machine answers, so a browser that connects again sends the text back, and the page keeps it until the answer is there, also while that machine is away. All of this goes there with the owner's key, over a link that sees the whole machine alone, and no tool of an agent holds it."
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.studio.results
    - ontic.studio.trends
    - ontic.studio.start
    - ontic.studio.machine
    - ontic.studio.asks
    - ontic.studio.folders
    - ontic.studio.judges
    - ontic.studio.linked
    - ontic.studio.linked_runs
    - ontic.studio.linked_judges
    - ontic.studio.linked_change
```
