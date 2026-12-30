# Makefile — boucle quality gates
# Targets: make check | make lint | make fix | make test | make install-hooks
# pre-commit/prek hooks and CI call these same targets so behavior never drifts.

SHELL := /usr/bin/env bash
.SHELLFLAGS := -eu -o pipefail -c

SHFMT_FLAGS := -i 2 -bn -ci -sr
BATS := bats

# Shell scripts in the repo: *.sh / *.bash files + scripts in bin/ whose
# SHEBANG says shell. bin/ is a mixed toolbox — bin/check-lessons is Python,
# for instance — and shellcheck does not skip a file it
# cannot parse: it reports SC1064/SC1073 and fails the whole lint run. Match
# on the shebang, the way the pre-commit hooks do (`types: [shell]`), so the
# next non-shell tool dropped into bin/ cannot turn CI red.
# Exclude .jcode/ — those scripts are upstream-vendored (synced by bin/update);
# reformatting them creates churn that the next update overwrites.
# Exclude bin/oc — it is upstream-vendored (synced by bin/update from boucle);
# the consumer copy may lag upstream's shfmt-conformant version until the next
# sync, and reformatting it locally creates churn the next update overwrites.
# NOTE: two make quirks constrain how this is written. An unescaped # starts
# a make comment even inside $(shell ...), hence \# in the pattern; and make
# matches parens inside $(shell ...), so an unbalanced ) — a `case` pattern,
# say — closes the call early. Keep every paren here balanced.
SHEBANG_RE := ^\#!.*\b(ba)?sh([[:space:]]|$$)
SH_FILES := $(shell git ls-files --cached --others --exclude-standard '*.sh' '*.bash' 'bin/*' ':!:.jcode' ':!:bin/oc' 2>/dev/null)
ALL_SH := $(shell for f in $(SH_FILES); do if echo "$$f" | grep -qE '\.(sh|bash)$$' || head -1 "$$f" 2>/dev/null | grep -qE '$(SHEBANG_RE)'; then echo "$$f"; fi; done | sort -u)

.PHONY: check check-shell lint fix test install-hooks check-sync

# Default: run everything.
check: lint test

# Manual run of the .boucle/ sync guard. Fail-open locally: a shallow clone or
# a repo with no CI context has no commit range to check, so a non-zero exit
# here is informational, not a gate. CI calls bin/check-boucle-sync directly
# (fail-closed) in the check job script block.
check-sync:
	@bin/check-boucle-sync || { echo "(check-boucle-sync skipped — likely shallow clone or no CI context)"; true; }

# Shell safety gate: bash -n, shellcheck at info severity (documented
# exclusions), trap-handler ordering and case exhaustiveness. Single source of
# truth shared by the pre-commit hook and CI's `make check` — see bin/check-shell.
check-shell:
	@bin/check-shell

# Static analysis: shell safety gate + shfmt diff (no modifications) + lessons lint.
lint: check-shell
	@command -v shfmt >/dev/null 2>&1 || { echo "ERROR: shfmt not installed (brew install shfmt)"; exit 1; }
	@files='$(ALL_SH)'; \
	[ -z "$$files" ] && { echo "No shell scripts to check"; exit 0; }; \
	echo ">> shfmt -d"; \
	printf '%s\n' $$files | xargs shfmt -d $(SHFMT_FLAGS)
	@echo ">> check-lessons"; \
	python3 bin/check-lessons LESSONS.yml
# Commit-message policy (lesson #130): a CI-skip marker disables the check job
# that would grade the commit. The commit-msg hook is the gate (make
# install-hooks); this is the backstop for a marked commit that is not the head
# of a pull request. It passes with a stated reason when the context offers no
# range (shallow clone, first commit).
	@echo ">> check-commit-msg"; \
	bin/check-commit-msg

# Apply formatting in place (local use only).
fix:
	@command -v shfmt >/dev/null 2>&1 || { echo "ERROR: shfmt not installed (brew install shfmt)"; exit 1; }
	@files='$(ALL_SH)'; \
	[ -z "$$files" ] && { echo "No shell scripts to format"; exit 0; }; \
	printf '%s\n' $$files | xargs shfmt -w $(SHFMT_FLAGS); \
	echo "Formatted $$files"

# Run bats unit tests.
# Hermeticity guard: unit tests MUST run against boucle's defaults, never
# against whatever runtime BOUCLE_* config happens to be in the environment.
# In CI the workflow/job `env:` block exports the repo's live config (e.g.
# BOUCLE_DEPLOY_MODE=external) into EVERY job — including check — and a bats
# helper that does not override a variable inherits it: the post-merge
# self-mode test flips into external mode and fails. Scrub all BOUCLE_* vars
# before the suite so results never depend on the host (fixes both the GitHub
# workflow and the GitLab check job, which share this target).
# Git-hook context guard: the same scrub applies to git's own hook exports
# (GIT_DIR & co) — see scripts/test.sh. This target is the documented mirror of
# that script, and `make check` can itself be invoked from a hook or a wrapper.
# Forge-identity guard: CI exports the checkout's own identity
# (GITHUB_REPOSITORY, CI_PROJECT_*), which inverts any "this is a consumer"
# assertion in CI while it stays green locally. Scrubbed for the same reason.
# CI_DEFAULT_BRANCH too: push_update reads it to build the engine-sync refspec
# (#263), so an ambient value would rewrite the refspec the fallback tests
# expect whenever the suite runs on a GitLab runner.
test:
	@command -v $(BATS) >/dev/null 2>&1 || { echo "ERROR: bats not installed (brew install bats-core)"; exit 1; }
	@for _v in $$(env | grep -oE '^BOUCLE_[A-Z0-9_]+'); do unset $$_v; done; \
	for _v in GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_PREFIX \
	GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_QUARANTINE_PATH; do unset $$_v; done; \
	for _v in $$(env | grep -oE '^GIT_PUSH_OPTION_[A-Z0-9_]+'); do unset $$_v; done; \
	for _v in GITHUB_REPOSITORY GITHUB_SERVER_URL GITHUB_API_URL \
	CI_PROJECT_ID CI_PROJECT_NAME CI_PROJECT_PATH CI_REPOSITORY_URL \
	CI_DEFAULT_BRANCH; do unset $$_v; done; \
	LC_ALL=C LC_NUMERIC=C $(BATS) --formatter tap test/

# Install pre-commit hooks (prek preferred, falls back to pre-commit).
install-hooks:
	@if command -v prek >/dev/null 2>&1; then \
		echo "Installing hooks via prek..."; \
		prek install -f; \
	elif command -v pre-commit >/dev/null 2>&1; then \
		echo "Installing hooks via pre-commit..."; \
		pre-commit install --install-hooks; \
	else \
		echo "ERROR: neither prek nor pre-commit installed."; \
		echo "Install one:  brew install prek   (recommended, no Python)"; \
		echo "          or:  brew install pre-commit"; \
		exit 1; \
	fi
	@echo "Hooks installed. Run 'make check' to validate."
