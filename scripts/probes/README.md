# Harness probes

These drivers start Claude Code, Codex app-server and agy the way Ontic does and record every line both ways. The 2026-12-07 capability spikes ran them. Their logs became the `probe_*` fixtures under `test/fixtures/claude` and `test/fixtures/codex`, which the harness tests replay.

Each driver spends a little real quota. Run them from a scratch directory, never from the repo.

- Claude: `node scripts/probes/claude/driver.js scripts/probes/claude/cl5.json`. The config names the prompts, the permission mode and the log path, relative to the current directory. Create its `runs/<probe>` and `logs` directories first. Set `CLAUDE_CONFIG_DIR` to the profile home to use.
- Codex: `python3 -I scripts/probes/codex/driver.py cx2b`. It writes under `$PROBE_DIR` (default `$TMPDIR/ontic-probes/codex`). `CODEX_SHIM` and `PROBE_CODEX_HOME` override the shim and the profile home.
- agy: `python3 -I scripts/probes/antigravity/run.py ag1`. It writes under `$PROBE_DIR` (default `$TMPDIR/ontic-probes/antigravity`). `AGY_SHIM` overrides the shim.
- A card question: `python3 -I scripts/probes/sealed.py claude haiku`, or `codex` and a model. It checks that a program with no tools opens no file, folder or picture that the prompt names. Run it for each new version of Claude Code or Codex.
- Through Ontic itself: `scripts/probes/tap.py` sits between Ontic and a harness shim and records its stdio in the same shape. Make one wrapper per harness name that execs it with the real shim, and point `config :ontic, Ontic.Runtime.Launch, shim_dir:` at them. The `probe_ag_*` fixtures came this way.

To turn a log into a fixture, run `python3 -I scripts/probes/scrub.py <log> test/fixtures/<harness>/probe_<name>.jsonl`, then `make scan-fixtures`.
