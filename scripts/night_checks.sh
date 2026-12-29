#!/usr/bin/env bash
# The night checks: a user's day in two linked throwaway installs, clicked in a real browser.
# The Browser checks workflow runs them every night. They run on no pull request.
#
#   scripts/night_checks.sh
#
# Needs Node with playwright (NODE_PATH may name its folder) and its Chromium, or NIGHT_BROWSER
# with the path of another one. NIGHT_ONLY=palette runs the checks whose names start with it,
# and NIGHT_PROOF names the folder for pictures and logs. ONTIC_BROWSER=webkit runs them in the
# engine of Safari and the Mac app. test/browser/night/run.cjs has the rest.
set -euo pipefail
cd "$(dirname "$0")/.."
export ONTIC_DB=sqlite MIX_ENV=test
mix do compile + assets.build
exec node test/browser/night/run.cjs
