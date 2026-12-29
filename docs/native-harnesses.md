# Harnesses without a profile registry

A starter install uses the account each CLI is signed in to, on macOS and Linux.
Install the CLI and sign in with it as the user who runs Ontic. Ontic uses every
harness it finds. To stop using one, turn it off in Settings, Profiles and models. The profile is `default`. A named profile needs a profile registry.

A background scan records the CLI version, the account check and the modes in
`/healthz` under `readiness.harnesses`. An empty `modes` list means the CLI is not
installed or not signed in. The top-level readiness fields still describe Codex for
older clients. A picker reads the last scan. It never contacts the provider.

| CLI | Ask me | Run free | Account check |
| --- | --- | --- | --- |
| Codex | Trusted hook and workspace sandbox | Trusted hook, no sandbox | App-server account read |
| Claude Code | Asks through its permission prompt | Runs without asking | `claude auth status` |
| Antigravity | Asks through ACP | Runs without asking | `agy usage` |
| Grok | Asks through its hook | Runs without asking | ACP sign-in with the cached token |

Every harness takes both modes. No CLI version turns a harness off, and an update of
a CLI changes nothing. In Run free the agent can use the shell and files outside its
work folder. A new Codex agent, or a thread with no
project, starts in Ask me until you pick Run free. A project's thread takes the
permission of its project manager. A switch to another harness keeps the permission.

To use a CLI outside the service path, name its absolute path.

| CLI | Setting |
| --- | --- |
| Codex | `ONTIC_CODEX_BIN` |
| Claude Code | `ONTIC_CLAUDE_BIN` |
| Antigravity | `ONTIC_AGY_BIN` |
| Grok | `ONTIC_GROK_BIN` |

## MCP servers

An agent starts with the MCP servers you picked for it. They come from mcpd, so a
server that mcpd does not serve shows as failed in Session info and the session goes
on.

Codex runs with every other server of your own Codex settings switched off. Claude
reads only the servers Ontic gives it. If Antigravity or Grok loads another server
from its own settings, the thread says so and the gate denies its tools.
The Operator starts in Ask me, even on a Run free definition.
