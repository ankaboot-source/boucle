#!/usr/bin/env bats
# test/gate.bats — BOUCLE_GATE_COMMAND, the deterministic gate that runs
# before the reviewer agent (#344).
#
# Contract: the exit code IS the verdict. 0 passes; any other exit, and a
# timeout, blocks — the reviewer agent is not invoked and the issue goes back
# to the worker with the command's output. No agent interprets the result
# (unlike BOUCLE_REVIEW_COMMAND, whose evidence an agent still grades).
# An empty variable means no gate and strictly unchanged behaviour.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  bats_require_minimum_version 1.5.0

  export BOUCLE_HOME="$BATS_TEST_DIRNAME/.."
  export BOUCLE_FORGE=gitlab
  export BOUCLE_FORGE_HOST=gitlab.example.com
  export BOUCLE_PROJECT_ID=1
  export BOUCLE_WORKSPACE="$BATS_TEST_TMPDIR/ws"
  export CI_PROJECT_DIR="$BATS_TEST_TMPDIR/proj"
  export BOUCLE_ISSUE="344"
  mkdir -p "$BOUCLE_WORKSPACE" "$CI_PROJECT_DIR"
  # shellcheck disable=SC1091
  source "$BOUCLE_HOME/bin/forge/common.sh"
  # shellcheck disable=SC1091
  source "$BOUCLE_HOME/lib/boucle.sh"
  # shellcheck disable=SC1091
  source "$BOUCLE_HOME/lib/boucle-ci/reviewer.sh"
}

teardown() {
  unset BOUCLE_GATE_COMMAND BOUCLE_GATE_COMMAND_TIMEOUT
}

health_rows() {
  cat "$BOUCLE_WORKSPACE/.boucle-state/$BOUCLE_ISSUE/health.jsonl" 2>/dev/null || true
}

# ── Syntax ────────────────────────────────────────────────────────────

@test "lib/boucle-ci/reviewer.sh parses without syntax error" {
  run bash -n "$BOUCLE_HOME/lib/boucle-ci/reviewer.sh"
  assert_success
}

# ── Status mapping (boucle_gate_run) ─────────────────────────────────

@test "exit 0 is PASS" {
  BOUCLE_GATE_COMMAND='echo "all green"'
  boucle_gate_run
  [ "$GATE_STATUS" = PASS ]
  [ "$GATE_EXIT" = 0 ]
  run printf '%s' "$GATE_TAIL"
  assert_output --partial "all green"
}

@test "a non-zero exit is FAIL and the output is kept" {
  BOUCLE_GATE_COMMAND='echo "FAIL src/a.test.ts"; exit 1'
  boucle_gate_run
  [ "$GATE_STATUS" = FAIL ]
  [ "$GATE_EXIT" = 1 ]
  run printf '%s' "$GATE_TAIL"
  assert_output --partial "FAIL src/a.test.ts"
}

@test "a timeout is TIMEOUT, never PASS" {
  BOUCLE_GATE_COMMAND='sleep 5'
  BOUCLE_GATE_COMMAND_TIMEOUT=1
  boucle_gate_run
  [ "$GATE_STATUS" = TIMEOUT ]
  [ "$GATE_EXIT" = 124 ]
}

@test "ANSI colour escapes are stripped from the gate output" {
  BOUCLE_GATE_COMMAND="printf 'ok \\033[31mred\\033[0m end\\n'"
  boucle_gate_run
  run printf '%s' "$GATE_TAIL"
  assert_output --partial "ok red end"
  [ "$(printf '%s' "$GATE_TAIL" | grep -c $'\033')" = 0 ]
}

@test "the gate command runs in the project directory" {
  BOUCLE_GATE_COMMAND='pwd'
  boucle_gate_run
  run printf '%s' "$GATE_TAIL"
  assert_output "$CI_PROJECT_DIR"
}

@test "a malformed timeout falls back to 900s" {
  BOUCLE_GATE_COMMAND='printf '%s' "${BOUCLE_GATE_COMMAND_TIMEOUT}"'
  BOUCLE_GATE_COMMAND_TIMEOUT="abc" boucle_gate_run
  run printf '%s' "$GATE_TAIL"
  assert_output 900
}

# ── Head checkout (boucle_gate_checkout_head) ────────────────────────

mk_remote() {
  git init -q "$BATS_TEST_TMPDIR/remote"
  git -C "$BATS_TEST_TMPDIR/remote" config user.email t@example.test
  git -C "$BATS_TEST_TMPDIR/remote" config user.name t
  echo base > "$BATS_TEST_TMPDIR/remote/file"
  git -C "$BATS_TEST_TMPDIR/remote" add file
  git -C "$BATS_TEST_TMPDIR/remote" commit -qm base
  git -C "$BATS_TEST_TMPDIR/remote" checkout -qb work
  echo "mr head" > "$BATS_TEST_TMPDIR/remote/file"
  git -C "$BATS_TEST_TMPDIR/remote" commit -qam "work"
  git -C "$BATS_TEST_TMPDIR/remote" update-ref refs/merge-requests/7/head HEAD
  git -C "$BATS_TEST_TMPDIR/remote" update-ref refs/pull/7/head HEAD
  git clone -q --depth 1 "file://$BATS_TEST_TMPDIR/remote" "$CI_PROJECT_DIR/repo"
  git -C "$CI_PROJECT_DIR/repo" config user.email t@example.test
  git -C "$CI_PROJECT_DIR/repo" config user.name t
  git -C "$BATS_TEST_TMPDIR/remote" rev-parse refs/merge-requests/7/head
}

@test "checkout moves the workspace to the MR head (GitLab ref)" {
  head=$(mk_remote)
  CI_PROJECT_DIR="$CI_PROJECT_DIR/repo" run boucle_gate_checkout_head 7 "$head"
  assert_success
  run git -C "$CI_PROJECT_DIR/repo" rev-parse HEAD
  assert_output "$head"
  run cat "$CI_PROJECT_DIR/repo/file"
  assert_output "mr head"
}

@test "checkout uses the GitHub pull ref" {
  head=$(mk_remote)
  BOUCLE_FORGE=github CI_PROJECT_DIR="$CI_PROJECT_DIR/repo" run boucle_gate_checkout_head 7 "$head"
  assert_success
  run git -C "$CI_PROJECT_DIR/repo" rev-parse HEAD
  assert_output "$head"
}

@test "checkout fails when the head does not match" {
  head=$(mk_remote)
  CI_PROJECT_DIR="$CI_PROJECT_DIR/repo" run boucle_gate_checkout_head 7 0000000000000000000000000000000000000000
  assert_failure
}

@test "checkout fails when the MR ref does not exist" {
  head=$(mk_remote)
  CI_PROJECT_DIR="$CI_PROJECT_DIR/repo" run boucle_gate_checkout_head 999 "$head"
  assert_failure
}

# ── Decision (boucle_review_gate) ────────────────────────────────────

flow_harness() {
  # Every stub records one line; note bodies go to $NOTES. The real
  # boucle_gate_run executes $GATE_STUB_CMD as the gate command.
  cat > "$BATS_TEST_TMPDIR/harness.sh" << HARNESS
#!/usr/bin/env bash
rec() { printf '%s\n' "\$*" >> "\$LOG"; }
forge_issue_note() { rec "note \$1"; printf '%s\n---\n' "\$2" >> "\$NOTES"; return 0; }
forge_issue_get() { printf '{"state":"%s"}\n' "\$ISSUE_STATE"; }
set_boucle_label() { rec "label \$2 \$3"; }
boucle_board_upsert() { rec "board"; }
chain_to_role() { rec "chain \$2 \$3"; return 0; }
job_link() { printf ' (job)'; }
boucle_escalation_diagnostic() { printf 'DIAG trigger=%s\n' "\$2"; }
resolve_reporter_id() { printf '42'; }
forge_mr_assign() { rec "assign \$1 \$2"; }
boucle_health_outcome() { rec "health \$2 \$3"; }
export LOG="\$LOG" NOTES="\$NOTES" ISSUE_STATE="${ISSUE_STATE:-opened}"
export BOUCLE_GATE_COMMAND="\$GATE_STUB_CMD"
export BOUCLE_GATE_COMMAND_TIMEOUT="${BOUCLE_GATE_COMMAND_TIMEOUT:-900}"
export BOUCLE_MAX_ITERATIONS="${BOUCLE_MAX_ITERATIONS:-5}"
export BOUCLE_ITERATION="${BOUCLE_ITERATION:-1}"
# shellcheck source=/dev/null
source "$BOUCLE_HOME/lib/boucle-ci/reviewer.sh"
# After the source, so the stub wins over the real function.
if [ -n "\${CHECKOUT_FAIL:-}" ]; then
  boucle_gate_checkout_head() { return 1; }
else
  boucle_gate_checkout_head() { :; }
fi
# The diff-size helpers live in lib/boucle.sh, which this harness does not
# source: stub them (\$DIFF_LIMIT as the configured limit, \$DIFF_COUNT as
# what the worker gate's yardstick would measure).
boucle_diff_size_limit() { echo "\${DIFF_LIMIT:-0}"; }
boucle_diff_size_count() { rec "diff-size-count"; echo "\${DIFF_COUNT:-0}"; }
boucle_review_gate 7 abcdef1234567890
# Keep boucle_review_gate's exit status the harness's own: tests assert it.
gate_rc=\$?
[ -z "\${BOUCLE_DIFF_SIZE_EVIDENCE:-}" ] || rec "diff-evidence \$BOUCLE_DIFF_SIZE_EVIDENCE"
exit "\$gate_rc"
HARNESS
  export LOG="$BATS_TEST_TMPDIR/actions.log" NOTES="$BATS_TEST_TMPDIR/notes.log"
  : > "$LOG"
  : > "$NOTES"
  run bash "$BATS_TEST_TMPDIR/harness.sh"
}

@test "no gate command: nothing runs, nothing is posted" {
  GATE_STUB_CMD='' flow_harness
  assert_success
  [ ! -s "$LOG" ]
  run cat "$NOTES"
  assert_output ""
}

@test "gate PASS: review proceeds, a pass note is posted, a health row is written" {
  GATE_STUB_CMD='true' flow_harness
  assert_success
  [ ! -s "$LOG" ] || ! grep -qE '^(chain|label)' "$LOG"
  noted=$(cat "$NOTES")
  run grep -F '<!-- boucle:gate v=1 status=pass exit=0 sha=abcdef1 -->' <<< "$noted"
  assert_success
  run grep -qF 'chain worker' "$LOG"
  assert_failure
}

@test "gate FAIL under the cap: reviewer skipped, worker re-triggered with the next iteration" {
  GATE_STUB_CMD='echo "expected 2, got 3"; exit 1' flow_harness
  assert_failure
  run grep -F 'label boucle:todo boucle::status::bot' "$LOG"
  assert_success
  run grep -F 'chain worker BOUCLE_ITERATION=2' "$LOG"
  assert_success
  run grep -qF 'boucle:human' "$LOG"
  assert_failure
  run grep -F '<!-- boucle:gate v=1 status=fail exit=1 sha=abcdef1 -->' "$NOTES"
  assert_success
  run grep -F 'expected 2, got 3' "$NOTES"
  assert_success
  run grep -F 'DIAG trigger=' "$NOTES"
  assert_failure
}

@test "gate TIMEOUT under the cap: blocks with a timeout note" {
  GATE_STUB_CMD='sleep 5' BOUCLE_GATE_COMMAND_TIMEOUT=1 flow_harness
  assert_failure
  run grep -F '<!-- boucle:gate v=1 status=timeout exit=124 sha=abcdef1 -->' "$NOTES"
  assert_success
  run grep -F 'chain worker BOUCLE_ITERATION=2' "$LOG"
  assert_success
}

@test "gate FAIL at the cap: structured diagnostic, then boucle:human, no re-trigger" {
  GATE_STUB_CMD='exit 3' BOUCLE_ITERATION=5 flow_harness
  assert_failure
  run grep -F 'DIAG trigger=gate-fail' "$NOTES"
  assert_success
  run grep -F 'label boucle:human boucle::status::human' "$LOG"
  assert_success
  run grep -F 'assign 7 42' "$LOG"
  assert_success
  run grep -qF 'chain worker' "$LOG"
  assert_failure
}

@test "gate TIMEOUT at the cap escalates with the timeout trigger" {
  GATE_STUB_CMD='sleep 5' BOUCLE_GATE_COMMAND_TIMEOUT=1 BOUCLE_ITERATION=5 flow_harness
  assert_failure
  run grep -F 'DIAG trigger=gate-timeout' "$NOTES"
  assert_success
}

@test "an unreachable MR head is never a pass: it escalates as gate-unavailable" {
  GATE_STUB_CMD='true' CHECKOUT_FAIL=1 flow_harness
  assert_failure
  run grep -F 'DIAG trigger=gate-unavailable' "$NOTES"
  assert_success
  run grep -F 'label boucle:human boucle::status::human' "$LOG"
  assert_success
}

@test "a blocked gate never re-triggers a worker on a closed issue" {
  GATE_STUB_CMD='exit 1' ISSUE_STATE=closed flow_harness
  assert_failure
  run grep -qF 'chain worker' "$LOG"
  assert_failure
}

@test "exit 127 is called out as an environment problem and escalates as gate-unavailable" {
  GATE_STUB_CMD='definitely-not-a-binary-344' flow_harness
  assert_failure
  run grep -F 'Exit 127 = command not found' "$NOTES"
  assert_success
  run grep -F 'DIAG trigger=gate-unavailable' "$NOTES"
  assert_success
  run grep -qF 'chain worker' "$LOG"
  assert_failure
}

# ── Health record ─────────────────────────────────────────────────────

@test "each gate run writes one health row with role gate" {
  BOUCLE_GATE_COMMAND='true'
  boucle_gate_checkout_head() { return 1; }
  forge_issue_note() { :; }
  boucle_escalation_diagnostic() { printf 'diag'; }
  resolve_reporter_id() { :; }
  boucle_review_gate 7 abcdef1234567890 >/dev/null 2>&1 || true
  run health_rows
  # The checkout is stubbed to fail: the row records exactly that — never a pass.
  assert_output --partial '"role":"gate","outcome":"unavailable"'
}

# ── Escalation diagnostic classes (lib/boucle.sh) ────────────────────

diag() {
  mkdir -p "$BOUCLE_WORKSPACE/.boucle-state/$BOUCLE_ISSUE"
  printf '%s\n' '{"role":"gate","outcome":"fail"}' '{"role":"gate","outcome":"pass"}' > "$BOUCLE_WORKSPACE/.boucle-state/$BOUCLE_ISSUE/health.jsonl"
  run boucle_escalation_diagnostic "$BOUCLE_ISSUE" "$1"
  assert_success
}

@test "diagnostic: gate-fail is model-side and counts the blocked runs" {
  diag gate-fail
  assert_output --partial 'class=gate-failure side=model trigger=gate-fail'
  assert_output --partial '1 blocked iteration(s)'
}

@test "diagnostic: gate-timeout has its own class" {
  diag gate-timeout
  assert_output --partial 'class=gate-timeout'
}

@test "diagnostic: gate-unavailable is harness-side" {
  diag gate-unavailable
  assert_output --partial 'class=gate-unavailable side=harness'
}

# ── Worker feedback channel ──────────────────────────────────────────

@test "gate feedback is the latest blocked note, and empty once the latest gate passed" {
  notes='[{"body":"<!-- boucle:agent -->\n<!-- boucle:gate v=1 status=pass exit=0 sha=2222222 -->"},{"body":"<!-- boucle:agent -->\n<!-- boucle:gate v=1 status=fail exit=1 sha=1111111 -->\nFAIL a.test"}]'
  run boucle_gate_feedback "$notes"
  assert_output ""
  notes='[{"body":"<!-- boucle:agent -->\n<!-- boucle:gate v=1 status=timeout exit=124 sha=3333333 -->\nlate"},{"body":"<!-- boucle:agent -->\n<!-- boucle:gate v=1 status=fail exit=1 sha=1111111 -->\nFAIL a.test"}]'
  run boucle_gate_feedback "$notes"
  assert_output --partial 'sha=3333333'
  [ "$(printf '%s' "$output" | grep -c 'sha=1111111' || true)" = 0 ]
}

@test "gate feedback carries the command output the worker must fix" {
  notes='[{"body":"<!-- boucle:gate v=1 status=fail exit=1 sha=1111111 -->\nFAIL src/dedup.test.ts: expected 1 duplicate"}]'
  run boucle_gate_feedback "$notes"
  assert_output --partial 'FAIL src/dedup.test.ts'
}

@test "blocked count ignores pass notes and an unparsable input reads as 0" {
  run boucle_gate_blocked_count '[{"body":"<!-- boucle:gate v=1 status=fail -->"},{"body":"<!-- boucle:gate v=1 status=pass -->"},{"body":"<!-- boucle:gate v=1 status=timeout -->"}]'
  assert_output 2
  run boucle_gate_blocked_count 'not json'
  assert_output 0
  run boucle_gate_blocked_count ''
  assert_output 0
}

# ── The diff-size fact rides the gate (#346) ──────────────────────────
# The reviewer is told the diff size only in a gated review: the gate's head
# checkout makes the count free, and an ungated review stays exactly what it
# is today.

@test "gate PASS with a diff-size limit: the reviewer is given the measured diff size" {
  DIFF_LIMIT=400 DIFF_COUNT=312 GATE_STUB_CMD='true' flow_harness
  assert_success
  run grep -F 'diff-size-count' "$LOG"
  assert_success
  run grep -F 'diff-evidence 312 changed lines (limit configured: 400)' "$LOG"
  assert_success
}

@test "gate PASS with no diff-size limit: nothing is measured, no fact is invented" {
  DIFF_COUNT=312 GATE_STUB_CMD='true' flow_harness
  assert_success
  run grep -F 'diff-size' "$LOG"
  assert_failure
}

@test "no gate command with a diff-size limit: no diff-size fact — an ungated review is unchanged" {
  DIFF_LIMIT=400 DIFF_COUNT=312 GATE_STUB_CMD='' flow_harness
  assert_success
  [ ! -s "$LOG" ]
}

@test "gate FAIL with a diff-size limit: no reviewer fact is produced" {
  # The reviewer is not invoked, so nothing is measured for it. The gate
  # blocks (exit 1 after re-routing the issue to the worker).
  DIFF_LIMIT=400 DIFF_COUNT=312 GATE_STUB_CMD='false' flow_harness
  [ "$status" -eq 1 ]
  run grep -F 'diff-size' "$LOG"
  assert_failure
}

@test "the reviewer diff-size fact measures a real diff with the worker gate's own yardstick" {
  FIX="$BATS_TEST_TMPDIR/evidence-repo"
  git init -q -b main "$FIX"
  git -C "$FIX" config user.email bot@boucle.local
  git -C "$FIX" config user.name up-bot
  printf '# project\n' > "$FIX/README.md"
  git -C "$FIX" add README.md
  git -C "$FIX" commit -qm init
  git -C "$FIX" checkout -q -b feature
  printf 'a\nb\nc\nd\ne\n' > "$FIX/feature.txt"
  git -C "$FIX" add feature.txt
  git -C "$FIX" commit -qm feature
  TMPF=$(mktemp)
  awk '/^boucle_review_diff_size_evidence\(\) \{/,/^}/' "$BOUCLE_HOME/lib/boucle-ci/reviewer.sh" > "$TMPF"
  run bash -c "cd '$FIX'; source '$BOUCLE_HOME/lib/diff-size.sh'; source '$TMPF'; BOUCLE_MAX_DIFF_LINES=400 boucle_review_diff_size_evidence main feature"
  assert_success
  assert_output "5 changed lines (limit configured: 400)"
  # A disabled limit (0) is not a fact to deliver.
  run bash -c "cd '$FIX'; source '$BOUCLE_HOME/lib/diff-size.sh'; source '$TMPF'; BOUCLE_MAX_DIFF_LINES=0 boucle_review_diff_size_evidence main feature"
  assert_success
  assert_output ""
  rm -f "$TMPF"
}
