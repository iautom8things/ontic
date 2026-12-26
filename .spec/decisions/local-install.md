---
id: ontic.decision.local_install
status: accepted
date: 2026-12-13
affects:
  - ontic.platform
---

# Keep starter installs separate from host deployment

## Context

The detached ship decision restricts deployment to the controller on the owner's hosts.
A starter install has no checkout, host controller or shared Postgres administrator.

## Decision

For starter installs only, this supersedes the single deployment command in
`ontic.decision.detached_ship`. The local CLI owns its user unit, private
settings and release selection. It never manages the host controller or its
current link. It verifies offline packages with a public key supplied separately
from the update. It migrates a database copy while the application is stopped.
One atomic settings change selects the tested release and database together.

A release names its database. A SQLite release runs without any Postgres tool.
On SQLite each database is one file, and the launcher points the link ontic.db
at the file the settings name, so the application needs no setting for it. An
update from Postgres to SQLite imports into a new file and keeps the old release
and cluster. Rollback over that move selects both again.

## Consequences

Updates need downtime, storage for a second database and permission to create
it. The previous database stays available for recovery. A binary rollback
keeps the active database and refuses an incompatible reader. Operators still
use the detached controller on existing hosts.
