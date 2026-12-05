#!/usr/bin/env bats
# Hydration of the per-issue health log (#250, #251, #253 row half).
#
# The defect: `boucle_metrics_hydrate_health` was LOCAL-FIRST. A terminal job
# (usually e2e or a doctor sweep, never the job that ran the worker) starts
# with an empty `.boucle-state/` on a cache miss, writes its own outcome line
# (`{"role":"e2e","outcome":"PASS"}`) and applies the terminal label. The row
# then summarised that one line: `terminal=done, runs=0`, empty models, null
# tokens — a degenerate SUCCESS row for an issue whose complete run log was
# already durable on the metrics branch.
#
# Hydration now UNIONs the local file and the branch raw log when the local
# file carries no run facts, exact-duplicate lines once; a local file that
# already has run facts stays offline. These tests pin the merge, the dedupe
# and the fail-open edges.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  REPO="$BATS_TEST_DIRNAME/.."
  TMP=$(mktemp -d)
  export BOUCLE_WORKSPACE="$TMP"
  mkdir -p "$TMP/.boucle-state/7"
}

teardown() {
  # Leave the directory before deleting it: several tests cd into $TMP to
  # exercise git behaviour against a scratch remote, and teardown runs in the
  # same shell as the test. Removing the shell's own CWD makes the suite exit
  # 1 with no failing test named.
  cd "$BATS_TEST_DIRNAME" 2> /dev/null || cd / || true
  rm -rf "$TMP"
}

lib() {
  # shellcheck source=/dev/null
  . "$REPO/lib/boucle.sh" 2> /dev/null || true
}

# The branch's durable run facts: two worker iterations with usage, plus the
# reviewer verdicts. No e2e outcome — that is what the terminal job writes.
run_facts() {
  cat > "$1" <<'EOF'
{"timestamp":"2026-12-03T20:00:00Z","role":"worker","iteration":1,"exit_code":0,"prompt_chars":100,"tokens":"120","cost_usd":"0.01","model":"m1","provider":"p","skills":["astro"],"arm":"full","setup_fail":""}
{"timestamp":"2026-12-03T20:10:00Z","role":"reviewer","outcome":"FAIL","detail":"iteration 1"}
{"timestamp":"2026-12-03T20:20:00Z","role":"worker","iteration":2,"exit_code":0,"prompt_chars":120,"tokens":"80","cost_usd":"0.02","model":"m1","provider":"p","skills":["astro"],"arm":"full","setup_fail":""}
{"timestamp":"2026-12-03T20:30:00Z","role":"reviewer","outcome":"PASS","detail":"iteration 2"}
EOF
}

metrics_remote() {
  # A bare repo standing in for origin, plus a working clone whose `origin`
  # points at it — hydration reads the raw log off `origin`.
  git init -q --bare "$TMP/origin.git"
  git init -q "$TMP/work"
  git -C "$TMP/work" remote add origin "$TMP/origin.git"
  cd "$TMP/work" || return 1
  export BOUCLE_WORKSPACE="$TMP/work"
  mkdir -p "$BOUCLE_WORKSPACE/.boucle-state/7"
}

# A row script with the forge stubbed, so boucle_metrics_row does not reach
# for the network. The row does not carry a `models` field (the digest derives
# it from raw); model availability surfaces as the ABSENCE of
# `model_unavailable` in telemetry_gap, so that is what the assertion pins.
# The fields selected are exactly the ones that made the row degenerate.
row_script() {
  cat > "$TMP/row.sh" <<EOF
. "$REPO/lib/boucle.sh" 2>/dev/null
forge_issue_notes() { echo '[]'; }
forge_mr_lookup_by_branch() { echo ''; }
forge_mr_notes() { echo '[]'; }
boucle_metrics_row 7 ${1:-done} | jq -c '{runs,tokens,iterations,telemetry_gap}'
EOF
}

run_row() {
  run bash -c "cd '$TMP/work' && BOUCLE_WORKSPACE='$TMP/work' bash '$TMP/row.sh'"
}

# ── the defect itself ────────────────────────────────────────────────

@test "hydrate: outcome-only local + branch run facts yields runs, models, tokens" {
  # The reported shape: the terminal job has only its fresh e2e outcome line.
  # Local-first returned it and the row reported runs=0 / models=[] /
  # tokens=null for a run the branch proves happened.
  lib
  metrics_remote
  run_facts "$BOUCLE_WORKSPACE/.boucle-state/7/health.jsonl"
  boucle_metrics_sync_health 7
  printf '%s\n' '{"timestamp":"2026-12-03T20:43:38Z","role":"e2e","outcome":"PASS"}' \
    > "$BOUCLE_WORKSPACE/.boucle-state/7/health.jsonl"

  row_script
  run_row
  assert_success
  assert_output '{"runs":2,"tokens":200,"iterations":2,"telemetry_gap":[]}'
}

@test "hydrate: a run fact from an earlier job survives a job with no cache" {
  # No local file at all is the cache-miss terminal job. The branch raw log is
  # the only source; the row must still be a measurement, not a gap row.
  lib
  metrics_remote
  run_facts "$BOUCLE_WORKSPACE/.boucle-state/7/health.jsonl"
  boucle_metrics_sync_health 7
  rm -rf "$BOUCLE_WORKSPACE/.boucle-state/7"

  row_script
  run_row
  assert_success
  assert_output '{"runs":2,"tokens":200,"iterations":2,"telemetry_gap":[]}'
}

# ── merge semantics ──────────────────────────────────────────────────

@test "hydrate: identical lines in both sources are counted once" {
  # The branch already carries the outcome line the re-run terminal job wrote
  # again. A naive union concatenates 5 branch lines + 1 local line = 6; the
  # exact-line set keeps the outcome once (5). Dedupe is exact, not fuzzy.
  lib
  metrics_remote
  local outcome='{"timestamp":"2026-12-03T20:43:38Z","role":"e2e","outcome":"PASS"}'
  run_facts "$BOUCLE_WORKSPACE/.boucle-state/7/health.jsonl"
  printf '%s\n' "$outcome" >> "$BOUCLE_WORKSPACE/.boucle-state/7/health.jsonl"
  boucle_metrics_sync_health 7
  # The terminal job has only its fresh outcome line locally.
  printf '%s\n' "$outcome" > "$BOUCLE_WORKSPACE/.boucle-state/7/health.jsonl"

  local merged
  merged=$(boucle_metrics_hydrate_health 7)
  [ "$merged" != "$BOUCLE_WORKSPACE/.boucle-state/7/health.jsonl" ]
  run bash -c "wc -l < '$merged'"
  assert_output "5"

  row_script
  run_row
  assert_success
  assert_output '{"runs":2,"tokens":200,"iterations":2,"telemetry_gap":[]}'
}

@test "hydrate: local-only keeps working with no branch to read" {
  # The merge must not make the local file depend on a remote that does not
  # exist (a local run, an engine repo without metrics enabled).
  lib
  git init -q "$TMP/work"
  export BOUCLE_WORKSPACE="$TMP/work"
  mkdir -p "$BOUCLE_WORKSPACE/.boucle-state/7"
  run_facts "$BOUCLE_WORKSPACE/.boucle-state/7/health.jsonl"

  row_script
  run_row
  assert_success
  assert_output '{"runs":2,"tokens":200,"iterations":2,"telemetry_gap":[]}'
}

@test "hydrate: branch fetch failure stays fail-open on the local file" {
  # Instrumentation is fail-open: an unreachable metrics branch must return
  # the local health log, never an empty result and never a failed lookup.
  lib
  git init -q "$TMP/work"
  git -C "$TMP/work" remote add origin "file:///definitely/not/a/repo"
  export BOUCLE_WORKSPACE="$TMP/work"
  mkdir -p "$BOUCLE_WORKSPACE/.boucle-state/7"
  printf '%s\n' '{"timestamp":"2026-12-03T20:43:38Z","role":"e2e","outcome":"PASS"}' \
    > "$BOUCLE_WORKSPACE/.boucle-state/7/health.jsonl"

  cat > "$TMP/hydrate.sh" <<EOF
. "$REPO/lib/boucle.sh" 2>/dev/null
boucle_metrics_hydrate_health 7
EOF
  run bash -c "cd '$TMP/work' && BOUCLE_WORKSPACE='$TMP/work' bash '$TMP/hydrate.sh'"
  assert_success
  assert_output "$BOUCLE_WORKSPACE/.boucle-state/7/health.jsonl"

  # And the row still exists, computed from what the local file holds.
  row_script
  run_row
  assert_success
  assert_output '{"runs":0,"tokens":null,"iterations":0,"telemetry_gap":["no_runs","model_unavailable","tokens_unavailable","cost_unavailable"]}'
}
