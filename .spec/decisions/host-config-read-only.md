---
id: ontic.decision.host_config_read_only
status: accepted
date: 2026-12-09
affects:
  - ontic.platform
  - ontic.agents
  - ontic.domains
---

# Ontic reads the host's agent setup and never writes it

## Context

The agent pages need to know what this machine has: which harness profiles are active, which shared skills dotfiles holds, and which mcpd mounts serve which profiles. That setup belongs to dotfiles and mcpd, which render, sync and fence it. Their files sit in the home folder next to credentials, and some of them sit on paths macOS can hold. A page that read them on every mount would stall with them, and a page that wrote them would race the tools that own them.

## Decision

- Ontic.HostCatalog reads the host's agent setup and nothing in Ontic writes it. A change to a profile, a skill or a mount happens in dotfiles or mcpd, and Ontic shows the command that makes it.
- The catalog reads only the active profiles through Ontic.Runtime.Profiles, each shared skill's SKILL.md head, and mcpd's mounts manifest, disabled switch and per-mount profile fences, and from the settings.json of Claude Code and Gemini CLI only whether they delete transcripts. It never reads a harness's .claude.json or mcpd's token, and it keeps no credential it passes over in config.json.
- Reads are lazy: a snapshot older than 5 minutes asks for a scan, Check now asks for one with a 5 s cooldown, and the app scans once at boot when background work runs. Nothing polls.
- One task reads at a time, raw and under a 2,000 ms deadline per file, on its own supervisor, so a stuck host read never takes a turn from Ontic.Ops.Disk or holds a page.
- Fences and compatibility show as quiet hints. mcpd enforces the fences, and the domain rule and the launch path stay the only gates.

## Consequences

A profile, skill or mount added on the host shows within 5 minutes of the next page visit, or at once after Check now. A stuck read leaves the last answer on screen, marked stalled, until the read returns. Ontic never repairs the host's setup itself, so a missing mount or a broken skill link reads as a note with the command that fixes it.
