---
id: ontic.decision.archive_peer_fetch
status: accepted
date: 2026-12-10
affects:
  - ontic.backfill
  - ontic.repo_backfill
---

# A repo backfill pulls Claude sessions from peers over the peer channel; the handover archive stays Downloads-only

## Context

04c D11 replaced an SSH fetch of triage-chief's transcript with a file import from Downloads, because launchd may not run ssh and a fetch by path would let Ontic read anything the remote shell can. That fit one archive moved once by hand. Repo projects need the Claude sessions of a repo from every machine the owner works on, again whenever they add sessions, and AirDropping dozens of files per repo per machine is the friction the backfill was meant to remove. Each machine already runs an Ontic with an authenticated peer channel (ontic.decision.fleet_transport), keyed per machine and scoped by domain in peers.json.

## Decision

A project with no handover collects sessions through its own peer routes: `POST /peer/v1/operator/backfill/sessions` lists a repo's sessions on the serving machine and `.../sessions/fetch` sends one. Both take the operator key only and a domain the caller's peers.json entry allows. Fetch takes a repo key, a profile and a session id, never a path, and serves only a file the serving machine's own discovery matcher lists for that repo, so the caller can name nothing outside a profile's `projects` folder for that repo. Bytes travel over the peer's stream channel, one file at a time, into a staging file the caller checks against the sender's sha256 before `Ontic.Archive.import/3` copies and freezes it as any other archive file.

The handover archive is unchanged: `import/2` still takes local files from Downloads, `handover_from` projects never fetch from a peer, and no code in `Ontic.Archive`, `Ontic.Backfill` or `Ontic.Sources` spawns ssh, scp or rsync. The peer channel's own ssh tunnel is the only transport.

## Consequences

A repo backfill needs no AirDrop and no Downloads access, and a peer that is offline, not upgraded or not sharing the domain shows as such on the tab instead of failing. Discovery and fetch must stay strict: the matcher is the boundary, so any change to it changes what a peer may send. Large sessions cost a stream channel for minutes, which is why pulls never use the rpc channel that carries approvals. The archive of a repo project grows by appends until its run starts and is then fixed, as the one-run rule already requires.
