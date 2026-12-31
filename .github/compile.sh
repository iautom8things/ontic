#!/usr/bin/env bash
# Compiles the app for the build jobs of ci.yml, on the build that the cache brought.
#
# A pull request compiles what changed since. Mix goes by the contents of the files, so the new
# times of a checkout do not matter. It misses one thing: a module that is gone while another one
# still calls it. So with a module gone the whole app is compiled. A run of main takes nothing on
# trust and always compiles all of it.
set -euo pipefail

mkdir -p _build
git grep -E '^ *def(module|protocol|impl) ' -- lib test/support | LC_ALL=C sort > _build/modules.now

whole=--force
if [ "${GITHUB_EVENT_NAME:-}" = pull_request ] && [ -f _build/modules ]; then
  gone=$(LC_ALL=C comm -23 _build/modules _build/modules.now)
  if [ -z "$gone" ]; then whole=; else echo "Compiles the whole app, since these are gone:"; echo "$gone"; fi
fi

mix compile --warnings-as-errors $whole
mv _build/modules.now _build/modules
