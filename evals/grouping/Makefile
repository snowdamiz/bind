# Local Makefile for evals/grouping (T2.6.3).
# Parent integration into the root Makefile can delegate with:
#   eval-grouping:
#   	$(MAKE) -C evals/grouping eval-grouping

NODE ?= node
LINES ?= 1000
SEED ?= bind-eval-v1
CONDITION ?= mined
PROFILE ?= bare
SHUFFLES ?= 1
MINER_CMD ?=

.PHONY: test score-fixture eval-oracle eval-grouping

test:
	$(NODE) --test test/*.test.mjs

score-fixture:
	$(NODE) src/cli.mjs score \
		--manifest fixtures/small-exact/manifest.ndjson \
		--predictions fixtures/small-exact/predictions-perfect.ndjson
	@echo ""
	$(NODE) src/cli.mjs score \
		--manifest fixtures/small-exact/manifest.ndjson \
		--predictions fixtures/small-exact/predictions-mixed.ndjson

eval-oracle:
	$(NODE) src/cli.mjs eval --condition sdk --adapter oracle --lines $(LINES) --seed $(SEED) --check-targets
	@echo ""
	$(NODE) src/cli.mjs eval --condition otel --adapter oracle --lines $(LINES) --seed $(SEED) --check-targets

# Runs grouping evaluation when MINER_CMD is provided (e.g. Mesh Drain from T2.3.1).
# Otherwise exits with an explicit disclosure that independent Drain is not yet integrated.
eval-grouping:
ifeq ($(strip $(MINER_CMD)),)
	$(NODE) src/cli.mjs eval --condition $(CONDITION) --profile $(PROFILE) --lines $(LINES) --seed $(SEED) --shuffles $(SHUFFLES)
else
	$(NODE) src/cli.mjs eval --condition $(CONDITION) --profile $(PROFILE) --lines $(LINES) --seed $(SEED) --shuffles $(SHUFFLES) --miner-cmd "$(MINER_CMD)"
endif
