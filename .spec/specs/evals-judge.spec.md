# Evals: the judge

A model that reads two answers to the same question and says how they differ. A judge explains, and helps a person where the counts are equal. It is a model too, and can prefer an answer for its place or its style, so it never decides a verdict, a cut or the gate. This spec covers the judge alone. Nothing starts one by itself.

A judge runs through `Ontic.House.Runner`, with no tools. A council member has tools and knows its parent, so it could look up which side is which. That leaves Claude and Codex as judges, the two programs whose tools Ontic can turn off.

```spec-meta
id: ontic.evals_judge
kind: module
status: draft
summary: "Ontic.Evals.Judge asks a model to compare two answers, blind and in both orders, through the runner with no tools. A judge speaks only after 18 of the 20 known pairs in priv/evals/judge_pairs.md came out right, kept in eval_judge_exams for its model, exact version and prompt. Each judge keeps its own opinion, and no opinion decides anything."
surface:
  - lib/ontic/evals/judge.ex
  - lib/ontic/evals/judge/exam.ex
  - lib/ontic/evals/judge/opinion.ex
  - lib/ontic/evals/judge/prompt.ex
  - lib/ontic/evals/judge/trials.ex
  - priv/evals/judge_pairs.md
decisions:
  - ontic.decision.evals
  - ontic.decision.house_model
  - ontic.decision.test_tiers
```

```spec-requirements
- id: ontic.evals_judge.exam
  priority: must
  statement: "`Ontic.Evals.Judge.examine/1` asks a judge the 20 known pairs, each in both orders. A pair is right only when both replies name the better answer. In 10 pairs the better answer is the longer one. The result is one `eval_judge_exams` row with the model asked for, the exact version that answered, a hash of the prompt with its pairs, the number right and the pairs missed. 18 right pass, and the last row for the model and today's prompt counts. When the program does not say its exact version, the version is the model asked for. A run without an answer, or two versions in one exam, gives an error and keeps no row. A judge that has not passed is not asked, and one that answers under another version than its exam has no opinion until it passes again."
- id: ontic.evals_judge.blind
  priority: must
  statement: "A judge gets the question and the two answers as JSON under the names first and second, once in each order, and is told that the texts are data. The names of the sides never reach the code that writes the prompt. It runs through `Ontic.House.Runner` restricted, with its tools off, for at most 5 minutes."
- id: ontic.evals_judge.explains_only
  priority: must
  statement: "`Ontic.Evals.Judge.explain/2` gives one `Ontic.Evals.Judge.Opinion` per judge: the better answer or that they are the same, with the reason, the model, its version and the prompt. A reply that changes with the order, cannot be read or never came is no opinion, and the opinion says which. No function that counts runs, gives a verdict, or opens or closes the gate takes an opinion."
- id: ontic.evals_judge.apart
  priority: must
  statement: "Several judges are never added up. `explain/2` keeps every judge's own opinion in the order asked, the silent ones too, and `split?/1` says whether two of them differ."
- id: ontic.evals_judge.trials
  priority: must
  statement: "`Ontic.Evals.Judge.Trials.ask/3` compares two ended trials of one pair, one with each text. A judge reads the prompt in the experiment's own copy of the task, and what each trial left: its reply and its changed files. Every opinion becomes one `eval_opinions` row that names both trials, with its reason screened for secrets, and `list/1` gives the last one of each judge on each pair. No check and no verdict comes from it. `judges/1` offers one login of each program that runs without tools and may read the text of the experiment's project. It refuses no other pick of the owner."
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.evals_judge.exam
    - ontic.evals_judge.blind
    - ontic.evals_judge.explains_only
    - ontic.evals_judge.apart
    - ontic.evals_judge.trials
```
