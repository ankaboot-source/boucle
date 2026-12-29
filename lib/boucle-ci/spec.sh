# shellcheck shell=bash
# shellcheck disable=SC2154
# NOTE: no shebang — this file is sourced, not executed.
# lib/boucle-ci/spec.sh — helpers of the spec seam: the triage spec is read
# by the worker (to seed state.md) and by the e2e FAIL arm (to carry the
# validated criteria into the follow-up issue, #454).
#
# Sourced by:
#   - lib/boucle-ci.sh (the `lib/boucle-ci/*.sh` glob), and
#   - lib/boucle-ci/worker.sh / lib/boucle-ci/e2e.sh inside the stage
#     function, so a stage sourced on its own (unit tests, bin/jc) still
#     resolves the helper — the gates.sh pattern.
# This file is the SINGLE source of truth for these helpers. A copy in a
# stage file is a regression: fix it here, not there.

# Extract one block of the triage spec's `## Criteria` section.
#   $1 = triage comment body
#   $2 = `### <name>` sub-header inside `## Criteria` (Acceptance,
#        Must-haves, Non-goals)
#   $3 = the standalone `## <name>` section the spec used before the
#        three were grouped under `## Criteria`
# The acceptance criteria, must-haves and non-goals were three top-level
# sections; they are now three sub-blocks of one `## Criteria` section, so
# the human reads one contract instead of three headers. Specs posted
# before that change are still in flight (an issue paused at needs-info,
# a spec awaiting approval), so the legacy section is the fallback — and
# state.md keeps its own three sections either way, because the reviewer
# and e2e agents read them from there.
#
# Two callers share it: the worker (seeding state.md) and the e2e FAIL arm
# (carrying the same contract into the follow-up issue, #454).
spec_criteria_block() {
  local body="$1" sub="$2" legacy="$3" out
  # The spec folds its contract inside a `<details>` block, so the block
  # that closes the fold (`</details>`) can follow a `###` block directly.
  # It is chrome, not a criterion: never seed it into state.md.
  out=$(printf '%s\n' "$body" | awk -v hdr="^### ${sub}[[:space:]]*$" '
    $0 ~ hdr { f = 1; next }
    /^#+ / { f = 0 }
    $0 ~ /^<\/?details/ { next }
    f')
  if [ -z "$(printf '%s' "$out" | tr -d '[:space:]')" ]; then
    out=$(printf '%s\n' "$body" | awk -v hdr="^## ${legacy}[[:space:]]*$" '
      $0 ~ hdr { f = 1; next }
      /^## / { f = 0 }
      f')
  fi
  printf '%s\n' "$out"
}
