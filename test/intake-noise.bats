#!/usr/bin/env bats
# test/intake-noise.bats — #372: the loop measures how much of its webhook
# intake led to work, and shows it on the status board.
#
# Measured on a consumer: 505 webhook pipelines for 5 worker runs, 5 completed
# reviews and 4 real triages, and nothing in the product that said so. The
# doctor stores a summary once per refresh window in the forge variable
# BOUCLE_INTAKE_SUMMARY; the board renders it.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  export BOUCLE_HOME="$PWD"
  export BOUCLE_FORGE=gitlab
}

# ── forge_intake_counts ───────────────────────────────────────────────────

# The glab stub is defined INSIDE the child shell (a bats function is not
# inherited by `bash -c`): page N comes from MOCK_PAGE_N, and every request
# path is appended to GLAB_LOG. <since> comes from MOCK_SINCE.
run_intake_counts_gitlab() {
  log="$BATS_TEST_TMPDIR/glab.log"
  : > "$log"
  run env -i PATH="$PATH" GLAB_LOG="$log" SINCE="2026-12-24T10:00:00Z" "$@" \
    bash -c '
      glab() {
        printf "%s\n" "$*" >> "$GLAB_LOG"
        local page
        page=$(printf "%s" "$*" | sed -n "s/.*page=\([0-9]*\).*/\1/p")
        eval "printf \"%s\\n\" \"\${MOCK_PAGE_${page}:-[]}\""
      }
      source bin/forge/gitlab.sh
      forge_intake_counts "$SINCE"
    '
}

job() { printf '{"name":"%s","created_at":"%s"}' "$1" "$2"; }

@test "forge_intake_counts (gitlab): counts dispatch jobs and role jobs since the window start" {
  run_intake_counts_gitlab \
    MOCK_PAGE_1="[$(job dispatch 2026-12-25T10:00:00Z),$(job deploy 2026-12-25T09:59:00Z),$(job worker 2026-12-25T09:00:00Z),$(job dispatch 2026-12-24T23:00:01Z),$(job reviewer 2026-12-23T00:00:00Z)]"
  assert_success
  # The reviewer job predates the window: it is what stops the listing, it
  # is not counted.
  assert_output "webhook=2 role=1 total=3 complete=1"
  run grep -c 'jobs?per_page=100&page=1' "$log"
  assert_output "1"
}

@test "forge_intake_counts (gitlab): the acceptance listing of the issue gives 10, 3 and 13" {
  jobs=""
  for i in 1 2 3 4 5 6 7 8 9 10; do
    jobs="${jobs:+$jobs,}$(job dispatch "2026-12-25T10:00:0$((i % 10))Z")"
  done
  jobs="$jobs,$(job worker 2026-12-25T09:00:00Z),$(job reviewer 2026-12-25T08:00:00Z),$(job e2e 2026-12-25T07:00:00Z)"
  jobs="$jobs,$(job check 2026-12-20T00:00:00Z)"
  run_intake_counts_gitlab MOCK_PAGE_1="[$jobs]"
  assert_success
  assert_output "webhook=10 role=3 total=13 complete=1"
}

@test "forge_intake_counts (gitlab): follows pages until a page reaches before the window" {
  run_intake_counts_gitlab \
    MOCK_PAGE_1="[$(job dispatch 2026-12-25T10:00:00Z),$(job dispatch 2026-12-25T09:00:00Z)]" \
    MOCK_PAGE_2="[$(job e2e 2026-12-24T11:00:00Z),$(job check 2026-12-20T00:00:00Z)]"
  assert_success
  assert_output "webhook=2 role=1 total=3 complete=1"
  run grep -c 'page=2' "$log"
  assert_output "1"
  run grep -c 'page=3' "$log"
  assert_output "0"
}

@test "forge_intake_counts (gitlab): reports a lower bound when the page cap is reached first" {
  run_intake_counts_gitlab BOUCLE_INTAKE_MAX_PAGES=2 \
    MOCK_PAGE_1="[$(job dispatch 2026-12-25T10:00:00Z)]" \
    MOCK_PAGE_2="[$(job dispatch 2026-12-25T09:00:00Z)]" \
    MOCK_PAGE_3="[$(job check 2026-12-20T00:00:00Z)]"
  assert_success
  assert_output "webhook=2 role=0 total=2 complete=0"
}

@test "forge_intake_counts (gitlab): an unreadable listing prints nothing, never zero" {
  run env -i PATH="$PATH" bash -c '
    source bin/forge/gitlab.sh
    glab() { return 1; }
    forge_intake_counts "2026-12-24T10:00:00Z"
  '
  assert_success
  assert_output ""
}

@test "forge_intake_counts (github): prints nothing — the count is unknown, not zero" {
  run bash -c '
    source bin/forge/github.sh
    _gh_api_silent() { echo "API MUST NOT BE CALLED"; return 1; }
    forge_intake_counts "2026-12-24T10:00:00Z"
  '
  assert_success
  assert_output ""
}

# ── doctor_intake_summary ─────────────────────────────────────────────────
#
# The forge primitives are stubbed INSIDE the child shell: a function defined
# in a bats test is not inherited by `bash -c`. The stored summary comes from
# MOCK_SUMMARY, the counts from MOCK_COUNTS; variable writes go to VAR_LOG.
run_intake_summary() {
  VAR_LOG="$BATS_TEST_TMPDIR/vars.log"
  : > "$VAR_LOG"
  run env -i PATH="$PATH" BOUCLE_HOME="$BOUCLE_HOME" VAR_LOG="$VAR_LOG" "$@" bash -c '
    forge_ci_var_get() { printf "%s" "${MOCK_SUMMARY:-}"; }
    forge_ci_var_set() { printf "%s=%s\n" "$1" "$2" >> "$VAR_LOG"; }
    forge_intake_counts() { printf "%s" "${MOCK_COUNTS:-}"; }
    source "$BOUCLE_HOME/lib/boucle-ci/doctor.sh"
    doctor_intake_summary
  '
}

@test "doctor_intake_summary: a stale or missing summary is recomputed and stored" {
  run_intake_summary MOCK_SUMMARY="" MOCK_COUNTS="webhook=40 role=2 total=42 complete=1"
  assert_success
  assert_output --partial "[boucle:intake] 24h: 40 webhook events, 2 role pipelines"
  run wc -l < "$VAR_LOG"
  assert_output "1"
  run grep -c '^BOUCLE_INTAKE_SUMMARY=.*webhook=40 role=2 total=42 complete=1$' "$VAR_LOG"
  assert_output "1"
}

@test "doctor_intake_summary: a fresh summary is not recomputed" {
  now=$(date +%s)
  run_intake_summary MOCK_SUMMARY="$now|webhook=40 role=2 total=42 complete=1" MOCK_COUNTS="webhook=9 role=9 total=18 complete=1"
  assert_success
  assert_output --partial "fresh"
  refute_output --partial "24h:"
  [ ! -s "$VAR_LOG" ]
}

@test "doctor_intake_summary: an older summary than the refresh interval is recomputed" {
  two_hours_ago=$(( $(date +%s) - 7200 ))
  run_intake_summary MOCK_SUMMARY="$two_hours_ago|webhook=1 role=0 total=1 complete=1" MOCK_COUNTS="webhook=7 role=1 total=8 complete=1"
  assert_success
  assert_output --partial "24h: 7 webhook events, 1 role pipeline"
  run grep -c '^BOUCLE_INTAKE_SUMMARY=' "$VAR_LOG"
  assert_output "1"
}

@test "doctor_intake_summary: a forge that cannot count stores nothing and says why" {
  run_intake_summary MOCK_SUMMARY="" MOCK_COUNTS=""
  assert_success
  assert_output --partial "not available"
  [ ! -s "$VAR_LOG" ]
}

@test "doctor_intake_summary: a page-capped count is logged as a lower bound" {
  run_intake_summary MOCK_SUMMARY="" MOCK_COUNTS="webhook=40 role=2 total=42 complete=0"
  assert_success
  assert_output --partial "lower bound"
}

@test "doctor_intake_summary: a non-numeric BOUCLE_INTAKE_REFRESH falls back to one hour" {
  forty_minutes_ago=$(( $(date +%s) - 2400 ))
  run_intake_summary BOUCLE_INTAKE_REFRESH=soon MOCK_SUMMARY="$forty_minutes_ago|webhook=1 role=0 total=1 complete=1" MOCK_COUNTS="webhook=9 role=9 total=18 complete=1"
  assert_success
  assert_output --partial "fresh"
  refute_output --partial "24h:"
}

# ── The board line ────────────────────────────────────────────────────────

@test "boucle_board_intake_line: renders a fresh summary" {
  run bash -c 'source lib/boucle.sh; boucle_board_intake_line "1766968800|webhook=40 role=2 total=42 complete=1" 1766972400'
  assert_success
  assert_output --partial "Intake (24 h, as of "
  assert_output --partial "40 webhook events"
  assert_output --partial "2 role pipelines"
}

@test "boucle_board_intake_line: marks a lower bound" {
  run bash -c 'source lib/boucle.sh; boucle_board_intake_line "1766968800|webhook=40 role=2 total=42 complete=0" 1766968800'
  assert_success
  assert_output --partial "at least 40 webhook events"
}

@test "boucle_board_intake_line: stays silent without a summary or when it is older than 48 h" {
  run bash -c 'source lib/boucle.sh; boucle_board_intake_line "" 1766972400'
  assert_success
  assert_output ""
  run bash -c 'source lib/boucle.sh; boucle_board_intake_line "1766968800|webhook=40 role=2 total=42 complete=1" $((1766968800 + 48 * 3600 + 1))'
  assert_success
  assert_output ""
}
