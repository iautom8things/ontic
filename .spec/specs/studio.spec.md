# The Studio

The page /evals shows what the owner's experiments found, and nothing links to it yet. It reads what `Ontic.Evals.Experiments` keeps and decides nothing: counts and verdicts are those of ontic.evals.

```spec-meta
id: ontic.studio
kind: workflow
status: draft
summary: "OnticWeb.StudioLive lists the experiments, shows each run of one as a mark and opens two runs beside each other. OnticWeb.Studio.Source reads them, and OnticWeb.Studio works out ranges, moves and where two runs part, with no query and no clock."
surface:
  - lib/ontic_web/live/studio_live.ex
  - lib/ontic_web/components/studio_components.ex
  - lib/ontic_web/studio.ex
  - lib/ontic_web/studio/source.ex
decisions:
  - ontic.decision.evals
  - ontic.decision.test_tiers
```

```spec-requirements
- id: ontic.studio.results
  priority: must
  statement: "/evals lists the owner's experiments and no other page links to it. The two questions, in your setup and clean room, stand in lists of their own and never in one table, and a question with nothing to show has no tab. An experiment shows its verdict in one of the six words, the counts of both sides and the range the real effect likely lies in, then each run as a mark by side and pair. A switch shows either the score or how the runs ended, never both in one mark. A trial that ended through no fault of its own shows as a place that waits, and the last start at a place counts. The open experiment follows its trials as they end. A pair opens at its own address with both runs' steps, texts, calls and files beside each other, says where their steps first differ, and shows no times when the two ran on different machines."
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.studio.results
```
