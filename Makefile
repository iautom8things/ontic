# Ontic's test tiers. Every target that runs tests first moves HOME and the
# XDG roots into a fresh tmp dir, so nothing a test builds from the
# environment lands in the real home (ontic.platform.make_redirects_home).
#
#   make gates            full lints + partitioned precommit suite
#   make test-partitioned partitioned precommit suite, sized to the cores (PARTITIONS, MAX_CASES)
#   make test-only        targeted subsystem tests: make test-only TAG=runtime
#   make gates-host       the built-in scanner over test/fixtures, then the :host and
#                         :concurrency tests (configured host only)
#   make e2e              the e2e tests, except Antigravity's
#   make e2e-agy          the Antigravity e2e tests, by hand inside a stage session
#
# gates-host, e2e and e2e-agy fail when zero tests ran, even when mix test
# exits 0. TEST_ARGS passes extra mix test arguments, such as one file.

SHELL := /bin/bash
.DEFAULT_GOAL := help

TEST_ARGS ?=
ifneq ($(ONTIC_GATE_NOTES),)
ifneq ($(findstring --exit-status,$(TEST_ARGS)),)
$(error ship gates refuse --exit-status in TEST_ARGS)
endif
endif
ifneq ($(origin ONTIC_LANE),undefined)
export ONTIC_LANE
export ONTIC_LANE_HOME ?= $(HOME)
export PARTITIONS ?= 2
export MAX_CASES ?= 4
TEST_RUNNER = bin/ontic-lane test "$$ONTIC_LANE" --single
else
TEST_RUNNER = mix test
endif
TAG ?=
FIXTURES ?= test/fixtures

# This host's own tool paths for the :host and e2e tests, when the checkout has them.
-include ops/host-tests.mk

HOST_SELECT := --only host --only concurrency
E2E_SELECT := --only e2e:true
E2E_AGY_SELECT := --only e2e:agy

# asdf, mise and Mix find their installs through HOME; pin the real ones before
# a recipe moves HOME. tmp_home copies in the .tool-versions asdf falls back to
# in a directory that pins no version, such as a test's tmp checkout. MIX_HOME
# is worked out once per make run, and not at all when the environment sets it.
export ASDF_DATA_DIR ?= $(HOME)/.asdf
export MISE_DATA_DIR ?= $(or $(XDG_DATA_HOME),$(HOME)/.local/share)/mise
ifndef MIX_HOME
export MIX_HOME := $(shell elixir -e 'IO.write(Mix.Utils.mix_home())')
endif

# Starts a recipe line in a fresh tmp HOME that is removed when it ends. The
# shell options are set here because macOS's make 3.81 ignores .SHELLFLAGS.
define tmp_home
set -eu -o pipefail; unset PHX_SERVER; \
tmp_home="$$(mktemp -d "$${TMPDIR:-/tmp}/ontic-home.XXXXXX")"; \
trap 'chmod -R u+rwX "$$tmp_home" 2>/dev/null || true; rm -rf "$$tmp_home"' EXIT; \
if [ -f "$$HOME/.tool-versions" ]; then cp "$$HOME/.tool-versions" "$$tmp_home/"; fi; \
export HOME="$$tmp_home" \
  XDG_STATE_HOME="$$tmp_home/.local/state" \
  XDG_DATA_HOME="$$tmp_home/.local/share" \
  XDG_CONFIG_HOME="$$tmp_home/.config" \
  XDG_CACHE_HOME="$$tmp_home/.cache"
endef

# $(call tier,<name>,<selection>) runs mix test on a selection and fails when
# no test ran, whatever mix test exited with: when mix test's last summary
# line, read without color codes, counts no test or only skipped ones, or
# there is no summary line. Doctests count as tests, so a summary of doctests
# alone passes. A bare "<N> failures" line, which counts no test, is not a
# summary and never resets the count.
define tier
@$(tmp_home); \
status=0; formatter=""; \
if [ "$(1)" = gates-host ] && [ -n "$${ONTIC_GATE_NOTES:-}" ]; then \
  export ONTIC_GATE_REPORT="$$tmp_home/1.json"; \
  formatter="--formatter ExUnit.CLIFormatter --formatter Ontic.ShipGateFormatter"; \
fi; \
(unset ONTIC_GATE_NOTES ONTIC_GATE_SHA; $(TEST_RUNNER) $(2) $(TEST_ARGS) $$formatter) 2>&1 | tee "$$tmp_home/mix-test.log" || status=$$?; \
if ! perl -ne 's/\e\[[0-9;]*m//g; next unless /^(?:(\d+) doctests?, )?(?:(\d+) tests?, )?\d+ failures?/ && (defined($$1) || defined($$2)); $$ran = ($$1 // 0) + ($$2 // 0); $$ran -= $$1 if /(\d+) skipped/; END { exit(($$ran // 0) > 0 ? 0 : 1) }' "$$tmp_home/mix-test.log"; then \
  echo "$(1): zero $(1) tests ran, failing" >&2; \
  exit 1; \
fi; \
if [ -n "$$formatter" ]; then \
  bin/ontic-gate-rerun host "$$tmp_home" "$$status" $(TEST_RUNNER) || exit $$?; \
  exit 0; \
fi; \
exit $$status
endef

.PHONY: help gates test-partitioned test-only gates-host scan-fixtures host-tests e2e e2e-agy

help: ## Lists the targets.
	@grep -E '^[a-z0-9-]+:.*## ' $(MAKEFILE_LIST) | sed -E 's/:.*## /\t/'

gates: ## Runs lints, spec validation, and the partitioned precommit test suite.
	@$(tmp_home); \
	MIX_ENV=test mix compile --warnings-as-errors; \
	MIX_ENV=test mix deps.unlock --check-unused; \
	mix format --check-formatted; \
	MIX_ENV=test mix ontic.lint.migrations; \
	MIX_ENV=test mix ontic.lint.literals; \
	MIX_ENV=test mix ontic.lint.tests; \
	MIX_ENV=test mix spec.validate; \
	SKIP_COMPILE=1 bin/ontic-test-partitioned $(TEST_ARGS)

test-partitioned: ## Runs the precommit test suite across parallel BEAMs, sized to the cores.
	@$(tmp_home); bin/ontic-test-partitioned $(TEST_ARGS)

test-only: ## Runs one subsystem tag (e.g. make test-only TAG=runtime). Fails on zero tests.
	@if [ -z "$(TAG)" ]; then echo "test-only: pass TAG=<subsystem> (see mix ontic.lint.tests)" >&2; exit 2; fi
	$(call tier,test-only,--only $(TAG))

gates-host: scan-fixtures host-tests ## Runs the built-in scanner over test/fixtures, then the :host and :concurrency tests. Fails on zero tests.

scan-fixtures: ## Fails when the built-in scanner finds a secret under test/fixtures.
	@$(tmp_home); \
	if [ ! -e "$(FIXTURES)" ] && [ ! -L "$(FIXTURES)" ]; then echo "scan-fixtures: no $(FIXTURES), nothing to scan"; exit 0; fi; \
	MIX_ENV=test mix ontic.scan.fixtures "$(FIXTURES)"

host-tests: ## Runs the :host and :concurrency tests. Fails on zero tests.
	$(call tier,gates-host,$(HOST_SELECT))

e2e: ## Runs the e2e tests, except Antigravity's. Fails on zero tests.
	$(call tier,e2e,$(E2E_SELECT))

e2e-agy: ## Runs the Antigravity e2e tests. Fails on zero tests.
	$(call tier,e2e-agy,$(E2E_AGY_SELECT))
