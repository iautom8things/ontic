---
id: ontic.decision.mcpd_mount_policy
status: accepted
date: 2026-12-08
affects:
  - ontic.runtime.floor
---

# Use mcpd's tool annotations for mounted MCP calls

## Context

The gate used words in MCP tool names to infer whether a call wrote to an external service. That routed unrelated calls through the outbox and missed tools whose behavior depends on their arguments. The installed manifest lists each mount's tools and annotates reads and destructive operations. It does not mark which tools mcpd already holds for approval, and dynamic backend tools are absent from the manifest.

## Decision

- At session open, read the installed mcpd tool manifest through `Ontic.Ops.Disk`. Cache it by modification time and size, and keep the snapshot and domain on the session's gate row. A missing or unreadable manifest supplies no hints. MCP allow and deny responses use the row without reading the disk or querying the database.
- Keep Slack, Jira and mcpd-questions calls without a read hint on the durable outbox route. Reserve relay for Ontic. Keep the existing Exoterm artifact policy.
- Allow annotated reads. Listed rival calls without a read hint run in every session. They first required a personal one. Allow the named connection and handle lifecycle tools on mcpd-selftest and the mounts in `HostDefaults.mcpd_lifecycle/0` when their manifest marks them non-destructive.
- Let mcpd own the approval for `mcpd-selftest.gated_echo` and the host's own tools in `HostDefaults.mcpd_approved/0`. Host tool names live there so the public export carries none. Ontic allows them through the floor without opening a second hold.
- Hold the remaining tools, including dynamic backend calls. Inspect string values in the input for SQL delete tokens to choose the hold class.

## Consequences

New sessions see a changed manifest. An existing session keeps the annotations it started with. A new backend tool needs an explicit read annotation to pass as a read. An unknown server still needs to be mounted before any tool can pass the gate.
