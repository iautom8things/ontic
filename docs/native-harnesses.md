# Native harnesses on a starter Mac

Enable the harness in the instance file and sign in with its CLI as the user who runs Ontic.
The native profile is `default`. A named profile requires an explicit legacy registry.

The background catalog records the OS, CLI version, account check and available modes
in `/healthz` under `readiness.harnesses`. An empty `modes` list means Ontic will refuse
the launch. The top-level readiness fields still describe Codex for older clients.
A picker reads the cached catalog. It never contacts the provider.

| CLI | Ask | Run free | Account check |
| --- | --- | --- | --- |
| Codex | Trusted hook and workspace sandbox | Trusted hook, no sandbox | App-server account read |
| Claude Code | Refused | Explicit opt-in | Claude auth status |
| Antigravity | Refused | Explicit opt-in | Signed-in quota response |
| Grok | Refused | Explicit opt-in | ACP authentication with the cached token |

Ask is the default. Only Codex proves its sandbox to Ontic. Run free allows shell and
file operations outside the work directory. To opt in, set the matching variable in the
release environment to the exact CLI version and select Run free when activating the
agent. A CLI upgrade requires a new opt-in. A session cannot switch to an unverified
mode. Native launches refuse external mcpd mounts.

| CLI | Optional absolute executable | Run free opt-in |
| --- | --- | --- |
| Codex | `ONTIC_CODEX_BIN` | None |
| Claude Code | `ONTIC_CLAUDE_BIN` | `ONTIC_CLAUDE_RUN_FREE_VERSION` |
| Antigravity | `ONTIC_AGY_BIN` | `ONTIC_AGY_RUN_FREE_VERSION` |
| Grok | `ONTIC_GROK_BIN` | `ONTIC_GROK_RUN_FREE_VERSION` |

## MCP isolation

Native Claude waits for a connected Ontic server and rejects other servers.
Grok checks the profile server list before sending a prompt. Antigravity disables
default customizations and refuses a populated or unreadable local MCP configuration.
These checks also apply after an upgrade. A saved Run free grant cannot override a
later revocation. Diagnose starts in Ask, even on a Run free definition.

## Model-free checks on macOS 27.3

| CLI version | Account used | Result |
| --- | --- | --- |
| Codex 0.177.1 | Empty home | Hook and sandbox passed. Sign-in required. |
| Claude Code 2.1.346 | Empty home | Protocol matched. Signed-in launch covered by fixture. |
| Antigravity 1.5.30 | Signed-in default | Account and protocol passed. Local MCP configuration now blocks native launch. |
| Grok 1.0.106 | Signed out | Protocol matched. Ontic refused launch. Cached login covered by fixture. |

These checks sent no model prompt. A handshake alone cannot verify a signed-in turn.
