---
id: ontic.decision.test_tiers
status: accepted
date: 2026-12-04
affects:
  - ontic.platform
  - ontic.harness.claude
  - ontic.harness.codex
  - ontic.harness.acp
  - ontic.outbox
  - ontic.tools
---

# CI, gates-host, e2e and e2e-agy tiers; zero tests fail a tier; every outside system sits behind a behaviour with a fake; tests never touch 7425 or the real home

## Context

The owner's rule is that tests run once, at the gate, and reviewers cite that run. Architecture 03 ran them once, in GitHub Actions. Red team 04b T2 rated that CRITICAL. A Linux runner has no claude, codex, agy or grok binary, no warden, transcript-grep or secret-scan, and no bw boards, mcpd, launchd or tailscale, so every host path was a manual demo. mcpd had already solved this with tiers that fail when zero tests ran, fake executables under test/support, and an e2e release on free ports that never touches port 7425.

04a T12 and 04b T8 found that Ontic's tests would run beside live systems. An earlier project's tests rewrote ~/.brain/config.json, and a 2026-12-03 run left ten /tmp files holding a live token. On homebox a test could reach the production mcpd on 127.0.0.1:7425, where a card is a real Slack DM, write to real bw boards, or spend quota in real profile homes. 04b T4 found that the SQL sandbox serializes the races the invariants must survive. 04b T22 noted that the Antigravity terms are unclear on unattended runs.

## Decision

Each tier runs once, where it can run:

| Tier | Where | What | Fails when |
| --- | --- | --- | --- |
| Primary gate (`mix precommit` and `mix spec.check --base origin/main`) | homebox, before PR review | Unit and property tests, sandbox integration, LiveView and nav tests, lint, `mix spec.validate`, and the diff against `origin/main` | Any failure |
| `make gates-host` | homebox, HOME and XDG roots in tmp | `:host` contracts against the real CLIs, the `:concurrency` suite outside the sandbox, fake-harness process tests under erlexec, model-free protocol canaries, `secret-scan scan` over test/fixtures | Any failure, or zero tests |
| `make e2e` | homebox, an e2e release and a scratch mcpd on free ports | Real harness sessions on the cheapest model: floor canaries, a draft to a card, resume after a kill, the MCP-set proof | Any failure, or zero tests |
| `make e2e-agy` | The same, run by hand inside a stage session the owner started | agy's e2e, never in a nightly job | Any failure, or zero tests |
| Acceptance | homebox production, with the owner | Stage X's list | Stage X |

- `.github/workflows/ci.yml` remains available on demand through `workflow_dispatch`. GitHub Actions does not run this workflow automatically on pull requests or pushes to `main`.
- `bin/ontic-ship` runs `make gates` (`mix precommit`) on homebox when the SHA has no passing GitHub Actions CI run. The separate `mix spec.check` runs before PR review.
- `ontic-ship` runs gates-host when a diff touches lib/ontic/runtime, lib/ontic/harness, the gate, lib/ontic/mcpd or migrations, and a harness's e2e when its stage lands. Reviewers cite that run instead of rerunning it.
- Every outside system (mcpd, bw, secret-scan, transcript-grep, agent-usage, the harness binaries, the archive freeze) sits behind a behaviour chosen by config, with a fake under test/support/bin on PATH and a `:host` contract test against the real tool. mcpd stubs replay mcpd's goldens through `Req.Test`.
- Isolation: `Ontic.Paths` takes every root from config, and config/test.exs puts them in a per-run tmp dir. The Makefile's test targets export HOME, XDG_STATE_HOME and XDG_DATA_HOME into tmp. test_helper.exs refuses to run when a root sits under the real home or a configured URL points at 127.0.0.1:7425. A Req adapter refuses real sockets in unit tests. In test, the profiles watcher, the mcpd poller, Recovery and Oban's cron do not start, and Oban runs `testing: :manual`.
- Test style: `start_supervised!`, monitors instead of sleeps, `now` passed in, element ids in LiveView tests, and look tests `async: false`. Every test carries `@tag spec: "<requirement id>"` and calls production code.
- Failure policy: a failing test or a compile error is fixed inside its stage before any dependent stage starts. A merge conflict between parallel stages keeps both sides and reruns that stage's gate. A live gate that fails after a ship runs `bin/ontic-ship-rollback <previous sha>`, and the fix happens in the same stage.

## Consequences

- The host paths (erlexec, real CLIs, launchd, real harness protocols) run under a gate instead of a demo.
- No test can raise a real Slack DM, write a real bw ticket, spend quota in a real profile home or leave a token in the owner's home.
- Each new outside boundary costs a behaviour, a fake and a host contract test in the stage that adds it.
- Stages that touch host paths also use the applicable gates-host and e2e tiers on homebox.
- e2e spends a little quota on each harness's cheapest model.
- agy's e2e needs the owner to have started the stage session.
- `mix spec.check` lists Must Haves that have neither a test nor a named manual check.
