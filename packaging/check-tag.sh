#!/usr/bin/env bash
# Resolve the exact remote tag, including annotated tags, even when a branch
# has the same name. A missing or moved tag must stop publication.
set -euo pipefail
api="repos/$GITHUB_REPOSITORY/git"
object=$(gh api "$api/ref/tags/$GITHUB_REF_NAME" --jq .object)
while [[ $(jq -r .type <<<"$object") == tag ]]; do
  object=$(gh api "$api/tags/$(jq -r .sha <<<"$object")" --jq .object)
done
jq -e --arg expected "$GITHUB_SHA" '.type == "commit" and .sha == $expected' <<<"$object" >/dev/null
