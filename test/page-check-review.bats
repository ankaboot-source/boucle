#!/usr/bin/env bats
#
# test/page-check-review.bats — the page-check battery's review-stage wiring
# (#459): when it is armed, what it posts, where its verdict goes, and the
# promise that a blocking result keeps the reviewer agent from running.
#
# The battery itself is covered by test/page-check.bats. What is covered HERE
# is the seam, and the seam has three failure modes that no other test can see:
#
#   1. A change with NO front impact must not start a battery (criterion 5):
#      no scan, no note, no health row — otherwise every docs-only MR pays for
#      a build and a browser.
#   2. A blocking verdict must mirror boucle_review_gate exactly: note first,
#      then boucle:todo, then a worker chain at iteration+1, and at the cap the
#      structured diagnostic with trigger `page-check`. A blocking result that
#      still invokes the reviewer burns a paid step on a decided question.
#   3. The marker MUST NOT be `boucle:gate`. boucle_gate_blocked_count counts
#      `boucle:gate` notes against the gate's own iteration cap, and
#      boucle_gate_feedback hands the worker the newest one — a page-check note
#      carrying that marker would double-count iterations and hide the gate's
#      feedback behind an a11y finding. The distinct marker is a contract, and
#      these tests pin it.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  bats_require_minimum_version 1.5.0

  REAL_HOME="$BATS_TEST_DIRNAME/.."
  export BOUCLE_FORGE=gitlab
  export BOUCLE_FORGE_HOST=gitlab.example.com
  export BOUCLE_PROJECT_ID=1
  export BOUCLE_ISSUE="459"
  export BOUCLE_WORKSPACE="$BATS_TEST_TMPDIR/ws"
  export CI_PROJECT_DIR="$BATS_TEST_TMPDIR/proj"
  mkdir -p "$BOUCLE_WORKSPACE" "$CI_PROJECT_DIR"

  # A fake engine home whose bin/page-check is the battery stub. BOUCLE_HOME is
  # pointed at it only AFTER the real reviewer.sh is sourced, so the library is
  # the one under test and only the executable is swapped.
  export FAKE_HOME="$BATS_TEST_TMPDIR/engine"
  mkdir -p "$FAKE_HOME/bin"
  cat > "$FAKE_HOME/bin/page-check" << 'PAGECHECK'
#!/usr/bin/env bash
set -uo pipefail
printf 'BASE=%s ARGS=%s\n' "${BASE:-}" "$*" >> "$PC_CALLS"
dump=""
base=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dump-findings) dump="${2:-}"; shift 2 ;;
    --base-findings) base="${2:-}"; shift 2 ;;
    *) shift ;;
  esac
done
if [ -n "$dump" ]; then
  # The base run: dump and never fail. PC_BASE_EXIT makes it unavailable.
  printf '{"version":1,"base":"%s","findings":[]}\n' "${BASE:-}" > "$dump"
  exit "${PC_BASE_EXIT:-0}"
fi
case "${PC_HEAD_MODE:-pass}" in
  fail)
    printf 'PAGE: new  button-name / target: #b1 — <button id="b1"></button>\n'
    printf 'PAGE SUMMARY: 1 new, 0 pre-existing, 0 informational\n'
    printf '[boucle] page-check: 1 new finding(s)\n' >&2
    exit 1
    ;;
  unavailable)
    printf '[boucle] page-check: every page was unreachable\n' >&2
    exit 2
    ;;
  *)
    printf 'PAGE: pre-existing  button-name / target: #b0 — <button id="b0"></button>\n'
    printf 'PAGE SUMMARY: 0 new, 1 pre-existing, 2 informational\n'
    exit 0
    ;;
esac
PAGECHECK
  chmod +x "$FAKE_HOME/bin/page-check"

  # shellcheck disable=SC1091
  source "$REAL_HOME/bin/forge/common.sh"
  # shellcheck disable=SC1091
  source "$REAL_HOME/lib/boucle.sh"
  # shellcheck disable=SC1091
  source "$REAL_HOME/lib/boucle-ci/reviewer.sh"

  export BOUCLE_HOME="$FAKE_HOME"
  export PC_CALLS="$BATS_TEST_TMPDIR/page-check.calls"
  export LOG="$BATS_TEST_TMPDIR/actions.log"
  export NOTES="$BATS_TEST_TMPDIR/notes.log"
  export EVIDENCE="$BATS_TEST_TMPDIR/evidence.txt"
  : > "$PC_CALLS"
  : > "$LOG"
  : > "$NOTES"
  : > "$EVIDENCE"
}

# flow_harness — run boucle_review_page_check 7 <head> <base> with every forge
# side effect recorded. `_boucle_page_check_tree_run` is replaced by a stub that
# invokes the fake bin/page-check against a fake local URL, so the rebuild
# machinery is not exercised here (it has its own test below); what is
# exercised is the DECISION.
flow_harness() {
  cat > "$BATS_TEST_TMPDIR/harness.sh" << HARNESS
#!/usr/bin/env bash
rec() { printf '%s\n' "\$*" >> "\$LOG"; }
forge_issue_note() { rec "note \$1"; printf '%s\n---\n' "\$2" >> "\$NOTES"; return 0; }
forge_issue_get() { printf '{"state":"%s"}\n' "\${ISSUE_STATE:-opened}"; }
set_boucle_label() { rec "label \$2 \$3"; }
boucle_board_upsert() { rec "board"; }
chain_to_role() { rec "chain \$2 \$3"; return 0; }
job_link() { printf ' (job)'; }
boucle_escalation_diagnostic() { printf 'DIAG trigger=%s\n' "\$2"; }
resolve_reporter_id() { printf '42'; }
forge_mr_assign() { rec "assign \$1 \$2"; }
boucle_health_outcome() { rec "health \$2 \$3 \$4"; }
export LOG NOTES
export BOUCLE_ISSUE=459 BOUCLE_MAX_ITERATIONS="\${BOUCLE_MAX_ITERATIONS:-5}"
export BOUCLE_ITERATION="\${BOUCLE_ITERATION:-1}"
export BOUCLE_HOME="\$FAKE_HOME" PC_CALLS="\$PC_CALLS"
export PC_BASE_EXIT="\${PC_BASE_EXIT:-0}" PC_HEAD_MODE="\${PC_HEAD_MODE:-pass}"
# shellcheck source=/dev/null
source "\$REAL_HOME/lib/boucle-ci/reviewer.sh"
_boucle_page_check_tree_run() {
  local sha="\$1" label="\$2" prefix="\$3"
  shift 3
  if [ "\$label" = base ] && [ -n "\${BASE_TREE_FAIL:-}" ]; then
    printf 'commit %s cannot be fetched or found locally\n' "\$sha" > "\$prefix.reason"
    return 1
  fi
  if [ "\$label" = head ] && [ -n "\${HEAD_TREE_FAIL:-}" ]; then
    printf 'BOUCLE_BUILD_CMD failed for %s\n' "\$sha" > "\$prefix.reason"
    return 1
  fi
  PORT=\$(( 12000 + RANDOM % 500 ))
  BASE="http://127.0.0.1:\$PORT" "\$BOUCLE_HOME/bin/page-check" "\$@" > "\$prefix.out" 2> "\$prefix.err"
  echo "\$?" > "\$prefix.rc"
  return 0
}
boucle_review_page_check 7 abcdef1234567890 fedcba0987654321
rc=\$?
printf '%s' "\${BOUCLE_PAGE_CHECK_EVIDENCE:-}" > "\$EVIDENCE"
exit "\$rc"
HARNESS
  run env \
    REAL_HOME="$REAL_HOME" FAKE_HOME="$FAKE_HOME" \
    LOG="$LOG" NOTES="$NOTES" EVIDENCE="$EVIDENCE" PC_CALLS="$PC_CALLS" \
    BOUCLE_WORKSPACE="$BOUCLE_WORKSPACE" \
    BOUCLE_FRONT_IMPACT_NONE="${BOUCLE_FRONT_IMPACT_NONE:-}" \
    BOUCLE_PREVIEW_URL="${BOUCLE_PREVIEW_URL:-}" \
    BOUCLE_ITERATION="${BOUCLE_ITERATION:-}" \
    BOUCLE_MAX_ITERATIONS="${BOUCLE_MAX_ITERATIONS:-}" \
    PC_BASE_EXIT="${PC_BASE_EXIT:-0}" \
    PC_HEAD_MODE="${PC_HEAD_MODE:-pass}" \
    BASE_TREE_FAIL="${BASE_TREE_FAIL:-}" \
    HEAD_TREE_FAIL="${HEAD_TREE_FAIL:-}" \
    ISSUE_STATE="${ISSUE_STATE:-}" \
    bash "$BATS_TEST_TMPDIR/harness.sh"
}

# ── arming ─────────────────────────────────────────────────────────────

@test "page-check: not armed on a change with no front impact — no scan, no note, no health row" {
  BOUCLE_FRONT_IMPACT_NONE=1 flow_harness
  assert_success
  [ ! -s "$PC_CALLS" ]
  [ ! -s "$LOG" ]
  [ ! -s "$NOTES" ]
  run cat "$EVIDENCE"
  assert_output ""
}

@test "page-check: armed without a preview URL rebuilds head AND base, base first" {
  flow_harness
  assert_success
  # Two invocations: the base (--dump-findings) then the head (--base-findings).
  [ "$(wc -l < "$PC_CALLS" | tr -d ' ')" = "2" ]
  run sed -n '1p' "$PC_CALLS"
  assert_output --partial "--dump-findings"
  run sed -n '2p' "$PC_CALLS"
  assert_output --partial "--base-findings"
}

@test "page-check: with a preview URL the head is scanned there, never rebuilt" {
  BOUCLE_PREVIEW_URL="https://preview.example.test/" flow_harness
  assert_success
  run grep -c 'BASE=https://preview.example.test/' "$PC_CALLS"
  assert_output 1
}

# ── outcomes ───────────────────────────────────────────────────────────

@test "page-check PASS: one machine note, a health row, and reviewer evidence" {
  PC_HEAD_MODE=pass flow_harness
  assert_success
  run grep -F '<!-- boucle:page-check v=1 status=pass sha=abcdef1234567890 exit=0 new=0 pre-existing=1 informational=2 -->' "$NOTES"
  assert_success
  run grep -F 'health gate pass' "$LOG"
  assert_success
  run grep -F 'page-check pass' "$LOG"
  assert_success
  run cat "$EVIDENCE"
  assert_output --partial "PASS"
  assert_output --partial "MUST NOT re-run the battery"
  # A pass must not re-trigger the worker.
  run grep -qE '^(chain|label)' "$LOG"
  assert_failure
}

@test "page-check FAIL under the cap: reviewer skipped, worker re-triggered at iteration+1" {
  PC_HEAD_MODE=fail flow_harness
  assert_failure 1
  run grep -F '<!-- boucle:page-check v=1 status=fail sha=abcdef1234567890 exit=1 new=1 pre-existing=0 informational=0 -->' "$NOTES"
  assert_success
  run grep -F 'PAGE: new  button-name' "$NOTES"
  assert_success
  run grep -F 'label boucle:todo boucle::status::bot' "$LOG"
  assert_success
  run grep -F 'chain worker BOUCLE_ITERATION=2' "$LOG"
  assert_success
  run grep -F 'health gate fail' "$LOG"
  assert_success
  run grep -qF 'boucle:human' "$LOG"
  assert_failure
}

@test "page-check FAIL at the cap: structured diagnostic with trigger page-check, then boucle:human" {
  PC_HEAD_MODE=fail BOUCLE_ITERATION=5 flow_harness
  assert_failure 1
  run grep -F 'DIAG trigger=page-check' "$NOTES"
  assert_success
  run grep -F 'label boucle:human boucle::status::human' "$LOG"
  assert_success
  run grep -qF 'chain worker' "$LOG"
  assert_failure
}

@test "page-check ADVISORY: no base build, head scanned uncompared, review proceeds" {
  BASE_TREE_FAIL=1 PC_HEAD_MODE=pass flow_harness
  assert_success
  run grep -F '<!-- boucle:page-check v=1 status=advisory' "$NOTES"
  assert_success
  run grep -F 'health gate advisory' "$LOG"
  assert_success
  run cat "$EVIDENCE"
  assert_output --partial "ADVISORY"
  assert_output --partial "MUST NOT re-run the battery"
}

@test "page-check UNAVAILABLE: no preview and a failed head rebuild, review proceeds" {
  HEAD_TREE_FAIL=1 flow_harness
  assert_success
  run grep -F '<!-- boucle:page-check v=1 status=unavailable' "$NOTES"
  assert_success
  run grep -F 'health gate unavailable' "$LOG"
  assert_success
  run cat "$EVIDENCE"
  assert_output --partial "UNAVAILABLE"
  assert_output --partial "MUST NOT re-run the battery"
}

@test "page-check: a blocked battery never re-triggers a worker on a closed issue" {
  PC_HEAD_MODE=fail ISSUE_STATE=closed flow_harness
  assert_failure 1
  run grep -qF 'chain worker' "$LOG"
  assert_failure
}

@test "page-check: a failing battery does not abort the reviewer stage under set -e" {
  # bin/jc runs this stage with `set -e`. A bare `page-check` invocation whose
  # exit code is captured afterwards would kill the job BEFORE the note and the
  # worker re-trigger — the issue would sit with no verdict and no explanation.
  # This test runs the exact wiring under set -e and demands the note anyway.
  cat > "$BATS_TEST_TMPDIR/sete.sh" << HARNESS
#!/usr/bin/env bash
set -euo pipefail
rec() { printf '%s\n' "\$*" >> "\$LOG"; }
forge_issue_note() { rec "note \$1"; printf '%s\n---\n' "\$2" >> "\$NOTES"; return 0; }
forge_issue_get() { printf '{"state":"opened"}\n'; }
set_boucle_label() { rec "label \$2 \$3"; }
boucle_board_upsert() { rec "board"; }
chain_to_role() { rec "chain \$2 \$3"; }
job_link() { printf ' (job)'; }
boucle_escalation_diagnostic() { printf 'DIAG trigger=%s\n' "\$2"; }
resolve_reporter_id() { printf '42'; }
forge_mr_assign() { rec "assign \$1 \$2"; }
boucle_health_outcome() { rec "health \$2 \$3"; }
export BOUCLE_ISSUE=459 BOUCLE_HOME="\$FAKE_HOME" BOUCLE_ITERATION=1 BOUCLE_MAX_ITERATIONS=5
export BOUCLE_PREVIEW_URL="https://preview.example.test/" PC_HEAD_MODE=fail
# shellcheck source=/dev/null
source "\$REAL_HOME/lib/boucle-ci/reviewer.sh"
boucle_review_page_check 7 abcdef1234567890 fedcba0987654321 || rc=\$?
exit "\${rc:-0}"
HARNESS
  run env REAL_HOME="$REAL_HOME" FAKE_HOME="$FAKE_HOME" LOG="$LOG" NOTES="$NOTES" \
    PC_CALLS="$PC_CALLS" PC_HEAD_MODE=fail \
    bash "$BATS_TEST_TMPDIR/sete.sh"
  assert_failure 1
  run grep -F '<!-- boucle:page-check v=1 status=fail' "$NOTES"
  assert_success
  run grep -F 'chain worker BOUCLE_ITERATION=2' "$LOG"
  assert_success
}

# ── the marker contract ────────────────────────────────────────────────

@test "page-check: the note never carries the boucle:gate marker" {
  # A shared marker would double-count the gate's iteration cap and make
  # boucle_gate_feedback hand the worker an a11y note as if it were the gate's.
  PC_HEAD_MODE=fail flow_harness
  run grep -c 'boucle:gate v=1' "$NOTES"
  assert_output 0
  run grep -c 'boucle:page-check v=1' "$NOTES"
  assert_output 1
}

@test "page-check: the blocked count and the feedback read the page-check marker only" {
  # Newest first, like the forge contract: a PASS note above a FAIL note means
  # there is nothing left to fix, so the feedback is empty by design.
  notes='[{"body":"<!-- boucle:page-check v=1 status=pass -->\nPAGE SUMMARY: 0 new"},{"body":"<!-- boucle:gate v=1 status=fail -->\nGATE"},{"body":"<!-- boucle:page-check v=1 status=fail -->\nPAGE: new  button-name / target: #b1"}]'
  run boucle_page_check_blocked_count "$notes"
  assert_output 1
  run boucle_page_check_feedback "$notes"
  assert_output ""
  notes='[{"body":"<!-- boucle:page-check v=1 status=fail -->\nPAGE: new  button-name / target: #b1"},{"body":"<!-- boucle:page-check v=1 status=pass -->"}]'
  run boucle_page_check_feedback "$notes"
  assert_output --partial "PAGE: new  button-name"
  # The gate readers must not see the page-check notes: two readers, two
  # markers, no cross-talk in either direction.
  run boucle_gate_blocked_count "$notes"
  assert_output 0
  run boucle_gate_feedback '[{"body":"<!-- boucle:page-check v=1 status=fail -->\nPAGE: new"}]'
  assert_output ""
  run boucle_page_check_feedback '[{"body":"<!-- boucle:gate v=1 status=fail -->\nGATE"}]'
  assert_output ""
}

# ── the rebuild itself ──────────────────────────────────────────────────

@test "page-check: the head is rebuilt in a throwaway worktree, served, then removed" {
  # Not stubbed here: this is the machinery. A real git repo, a real build
  # command, a real static server on a PID-derived port, and — the part that
  # silently leaks on an ephemeral runner and bites the next job on a shared
  # one — a worktree that must be gone afterwards.
  local repo="$BATS_TEST_TMPDIR/repo" prefix="$BATS_TEST_TMPDIR/head"
  git init -q -b main "$repo"
  git -C "$repo" config user.email t@example.test
  git -C "$repo" config user.name t
  printf 'hello\n' > "$repo/index.html"
  git -C "$repo" add index.html
  git -C "$repo" commit -qm init
  local head
  head="$(git -C "$repo" rev-parse HEAD)"

  # The fake battery asserts it is served the built tree, not an error page.
  cat > "$FAKE_HOME/bin/page-check" << 'PAGECHECK'
#!/usr/bin/env bash
set -uo pipefail
body="$(curl -sf --max-time 5 "${BASE}/" || true)"
printf '%s\n' "$body" >> "$PC_CALLS"
case "$body" in
  *"built by the stub"*) printf 'PAGE SUMMARY: 0 new, 0 pre-existing, 0 informational\n'; exit 0 ;;
  *) printf '[boucle] page-check: unexpected body %s\n' "$body" >&2; exit 2 ;;
esac
PAGECHECK
  chmod +x "$FAKE_HOME/bin/page-check"

  cat > "$BATS_TEST_TMPDIR/rebuild.sh" << HARNESS
#!/usr/bin/env bash
set -uo pipefail
REAL_HOME="\${REAL_HOME:?}"
# shellcheck source=/dev/null
source "\$REAL_HOME/lib/boucle-ci/reviewer.sh"
export BOUCLE_PAGE_CHECK_TMP="\${TMPDIR:-/tmp}/boucle-page-check-test-\$\$"
mkdir -p "\$BOUCLE_PAGE_CHECK_TMP"
( _boucle_page_check_tree_run "$head" head "$prefix" )
rc=\$?
[ "\$rc" = 0 ] || { echo "tree run failed: \$(cat "$prefix.reason" 2>/dev/null)"; exit 1; }
[ "\$(cat "$prefix.rc")" = 0 ] || { echo "battery exited \$(cat "$prefix.rc")"; cat "$prefix.err"; exit 1; }
rm -rf "\$BOUCLE_PAGE_CHECK_TMP"
HARNESS

  run env \
    REAL_HOME="$REAL_HOME" \
    CI_PROJECT_DIR="$repo" \
    BOUCLE_BUILD_OUTPUT="public" \
    BOUCLE_BUILD_CMD='mkdir -p "$BOUCLE_BUILD_OUTPUT" && printf "built by the stub\n" > "$BOUCLE_BUILD_OUTPUT/index.html"' \
    BOUCLE_HOME="$FAKE_HOME" \
    PC_CALLS="$PC_CALLS" \
    BOUCLE_PAGE_CHECK_READY_PROBES=40 \
    bash "$BATS_TEST_TMPDIR/rebuild.sh"
  assert_success
  run grep -c 'built by the stub' "$PC_CALLS"
  assert_output 1
  # The worktree is gone, and git no longer knows about it.
  run git -C "$repo" worktree list --porcelain
  assert_output "$(printf 'worktree %s\nHEAD %s\nbranch refs/heads/main\n' "$repo" "$head")"
}
