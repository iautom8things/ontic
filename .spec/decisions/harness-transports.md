---
id: ontic.decision.harness_transports
status: accepted
date: 2026-12-04
affects:
  - ontic.harness.claude
  - ontic.harness.codex
  - ontic.harness.acp
  - ontic.runtime.session
---

# Claude on stream-json, Codex on app-server, Antigravity and Grok on one in-house ACP v1 client; Grok asks them in week one

## Context

The spec requires every agent to run on Claude, Codex, Antigravity or Grok, delivered in that order, with Grok the only Must Have that may slide. The harness interfaces checked on 2026-12-03 were Claude stream-json, Codex app-server, Antigravity `agy acp` and `-p` (agy 1.5.23), and Grok through `grok agent stdio` on the installed legacy 1.0.70. Grok Build 2.0 replaced the CLI upstream on Nov 30, 2026, and is not installed.

The Antigravity terms, revised Nov 30, 2026, allow the unmodified harness over ACP or `-p` and forbid token reuse, internal APIs and account pooling. They are unclear on unattended runs. Grok through the official CLI on their own account is probably allowed.

Architecture 03 §5.5 explains the split. Claude and Codex have no native ACP, and the ACP adapters for them lag their SDKs and hide approval and token-usage detail. ACP is the rich path the Antigravity terms allow, and the only path that gives Grok a blocking pre-tool hook. Claude's stream-json control messages have no published contract.

The red team trimmed Grok and agy. 04c D10 deferred the Grok shim and warden's Grok normalization, so 05 reading 13 runs Grok ask-me only in week one. 04c D9 deferred `conversations.read` on agy and Grok. 04b T6 showed that fixtures pinned to a version cannot notice when the installed binary changes.

## Decision

- Claude: `claude -p` with stream-json input and output, `control_request` and `control_response` (can_use_tool, interrupt, mcp_status), `--resume`, and `--strict-mcp-config` with a mode-0600 MCP config file. A fixture test pins the installed 2.1.336. If a release breaks the protocol, the fallback is a small TypeScript sidecar on the current Agent SDK.
- Codex: `codex app-server` over stdio JSON-RPC, with the schema generated at 0.173 into priv/codex_schema and a contract test. Sessions use `thread/start`, `thread/resume`, `item/*/requestApproval`, `turn/interrupt` and `thread/tokenUsage/updated`. MCP comes through `-c mcp_servers.ontic.url=...` with `bearer_token_env_var`, and every other server is disabled.
- Antigravity: the unmodified `agy acp` on one unpooled account. The client identifies itself as "ontic" with the release version, never passes `--override_user_agent_name` or `--cloud_code_endpoint`, and never reads or reuses the account's tokens. The system prompt goes through `_meta.antigravity.systemPrompt.append`. MCP goes over HTTP if spike S0a shows it works, else through the stdio bridge in priv/bin/ontic-mcp-stdio. The floor goes through warden's plugin hooks if they fire under `agy acp`, else agy runs ask-me.
- Grok: `grok agent stdio` on the installed 1.0.70 with HTTP MCP. Ontic answers `x.ai/hooks` pre_tool_use with `Gate.classify/2`. Grok runs ask-me in week one, and Ontic drops the secret-env names from its env, since Grok has no shim yet. The Grok shim and warden's Grok normalization come after week one.
- Antigravity and Grok share one in-house ACP v1 client, `Ontic.Harness.ACP`: `initialize`, `session/new`, resume or load, `session/prompt`, `session/update` with unknown variants ignored, `session/request_permission`, `session/cancel` and `session/close`. It correlates ids, keeps a pending-request map, and has no queue that drops events. It stays close to ACP v2's running, idle and requires_action states.
- Every harness module emits the same `Ontic.Harness.Event` shape.
- `conversations.read` covers Claude and Codex. It extends to agy or Grok only if S0a shows that harness cannot resume by id.
- Each harness has a model-free protocol canary against the installed binary. `ontic-ship` runs it, `/healthz` caches it hourly, and a nightly job raises a `protocol_drift` pending item on a mismatch. Each session row records the binary version. agy's canary is `initialize` only, and agy's e2e runs only inside a stage session the owner started (`make e2e-agy`), never in a nightly job.
- Build order: Claude in C2, then Codex (G1) and Antigravity (G2) in parallel, then Grok (H) on G2's ACP core.

## Consequences

- No Node adapter and no third-party ACP stack. Ontic owns a few hundred lines of ACP client.
- Any Claude release can break the protocol. The pinned fixture, the canary and the session's binary version catch it, and the sidecar is the way out.
- Antigravity use stays inside its terms as written. Ontic starts no unattended agy model call.
- A Grok worker waits on the owner for every tool in week one, and the worker picker says "asks you for every tool".
- If agy's plugin hooks do not fire under `agy acp`, agy runs ask-me and can still pass acceptance.
- If Grok is the last Must Have left when everything else passes, the owner may record the slide, and acceptance proceeds without it.
- A swap changes only the harness and model. Instructions, skills and Ontic's tools stay the same.
