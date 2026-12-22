---
id: ontic.decision.starter_artifacts
status: accepted
date: 2026-12-13
affects:
  - ontic.platform
  - ontic.harness.claude
---

# Build starter releases on each target

## Context

The launcher and the offline updater unpack different directory layouts.
Neither public runners nor starter hosts have the operator's private scanner.

## Decision

Package both archives from one native assembly. Sign the download checksums
and the offline manifest separately. Verify both with the public key derived
from the signing key. Installers need an independent copy of the public key.
Only tagged builds may use the release key.

For fixture scanning only, this supersedes the external scanner command in
`ontic.decision.test_tiers`. Run the built-in scanner on every regular file.
Allow only the exact recorded protocol placeholders. Leave operator runtime
screening and external scanner contract tests unchanged.

## Consequences

Each target needs a native build and a disposable boot before publication.
The built-in scanner detects patterns. It cannot consult private known values.
A fixture finding stops the gate without printing the matched text.
