#!/usr/bin/env bats
# test/doctor-schedule.bats — #373: with the strict mode on, the doctor runs
# from its own schedule only; bin/setup creates and marks that schedule;
# bin/doctor reports a strict mode that would never run.
#
# The doctor job used to run in every `schedule` pipeline of the project. On
# a consumer with 15 unrelated schedules, 113 of 364 doctor runs in 10.5
# days came from them.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  load 'test_helper/ci-rules'
  export BOUCLE_HOME="$PWD"
  if ! command -v python3 > /dev/null 2>&1; then skip "python3 not installed"; fi
  python3 -c 'import yaml' 2> /dev/null || skip "PyYAML not installed"
}

# ── The job's rules ───────────────────────────────────────────────────────

@test "strict mode off: every schedule pipeline still runs the doctor" {
  run ci_eval_job doctor CI_PIPELINE_SOURCE=schedule BOUCLE_ENABLED=true
  assert_output "included"
  run ci_eval_job doctor CI_PIPELINE_SOURCE=schedule BOUCLE_ENABLED=true BOUCLE_DOCTOR_STRICT_SCHEDULE=false
  assert_output "included"
}

@test "strict mode on: a schedule without the marker variable does not run the doctor" {
  run ci_eval_job doctor CI_PIPELINE_SOURCE=schedule BOUCLE_ENABLED=true BOUCLE_DOCTOR_STRICT_SCHEDULE=true
  assert_output "excluded"
  run ci_eval_job doctor CI_PIPELINE_SOURCE=schedule BOUCLE_ENABLED=true BOUCLE_DOCTOR_STRICT_SCHEDULE=true BOUCLE_DOCTOR_SCHEDULE=false
  assert_output "excluded"
}

@test "strict mode on: the doctor's own schedule still runs it" {
  run ci_eval_job doctor CI_PIPELINE_SOURCE=schedule BOUCLE_ENABLED=true BOUCLE_DOCTOR_STRICT_SCHEDULE=true BOUCLE_DOCTOR_SCHEDULE=true
  assert_output "included"
}

@test "the doctor never runs on a trigger or a push pipeline" {
  run ci_eval_job doctor CI_PIPELINE_SOURCE=trigger BOUCLE_ENABLED=true
  assert_output "excluded"
  run ci_eval_job doctor CI_PIPELINE_SOURCE=push BOUCLE_ENABLED=true
  assert_output "excluded"
}

# ── bin/setup: ensure_doctor_schedule ──────────────────────────────────────

# Loads ensure_doctor_schedule from bin/setup (the script runs its whole body
# when sourced) and runs it with glab stubbed. The stub answers the schedule
# listing from MOCK_SCHEDULES, tells a freshly created schedule apart with
# MOCK_CREATED_ID, and records every call in SETUP_LOG.
#
# The double refuses what the real API refuses. GitLab returns a schedule's
# variables in the schedule detail (GET /pipeline_schedules/<id>) only: the
# list carries none and GET /pipeline_schedules/<id>/variables is a 404. So
# each mocked schedule carries its `variables`, like the real detail for an
# account allowed to see them, and any other GET exits 1 with GitLab's error
# body on stdout. Three knobs model what bin/setup must tell apart:
# MOCK_DETAIL_NO_VARIABLES=true hides the field (GitLab shows it to a
# Maintainer, an Owner or the schedule owner only), MOCK_DETAIL_ERROR
# ("500 Internal Server Error") makes the detail unreadable, and
# MOCK_DETAIL_EMPTY=true answers a successful call with nothing.
run_ensure_doctor_schedule() {
  export SETUP_LOG="$BATS_TEST_TMPDIR/setup.log"
  : > "$SETUP_LOG"
  # The function runs under bin/setup's own shell options.
  run env -i PATH="$PATH" HOME="$BATS_TEST_TMPDIR" SETUP_LOG="$SETUP_LOG" "$@" bash -c '
    set -euo pipefail
    HOST=gitlab.example
    PROJECT_ID=1
    DEFAULT_BRANCH=master
    PASS=0 FAIL=0 SKIP=0
    DRY_RUN="${MOCK_DRY_RUN:-false}"
    run() {
      if [ "$DRY_RUN" = "true" ]; then echo "[dry-run] $*"; else eval "$@"; fi
    }
    log_pass() { echo "PASS: $1"; }
    log_fail() { echo "FAIL: $1" >&2; FAIL=$((FAIL + 1)); }
    log_skip() { echo "SKIP: $1"; }
    # glab prints the error body on stdout, the status on stderr, and exits 1.
    http_error() { printf "{\"error\":\"%s %s\"}" "$1" "$2"; echo "glab: HTTP $1" >&2; return 1; }
    glab() {
      printf "%s\n" "$*" >> "$SETUP_LOG"
      case "$*" in
        *"-X POST /projects/1/pipeline_schedules -f"*) CREATED=1; printf "{\"id\":%s}\n" "${MOCK_CREATED_ID:-77}" ;;
        *"-X POST /projects/1/pipeline_schedules/"*) printf "{\"key\":\"BOUCLE_DOCTOR_SCHEDULE\",\"value\":\"true\"}\n" ;;
        *"/pipeline_schedules?per_page=100")
          if [ -n "${CREATED:-}" ]; then
            printf "[{\"id\":%s,\"description\":\"boucle doctor — orphan recovery\"}]\n" "${MOCK_CREATED_ID:-77}"
          else
            printf "%s\n" "${MOCK_SCHEDULES:-[]}" | jq -c "map(del(.variables))"
          fi
          ;;
        *"/pipeline_schedules/"*"/variables") http_error 404 "Not Found" ;;
        *"/pipeline_schedules/"*)
          call="$*"
          route="${call##*/pipeline_schedules/}"
          known="${MOCK_SCHEDULES:-[]}"
          if [ -n "${CREATED:-}" ] && [ "$route" = "${MOCK_CREATED_ID:-77}" ]; then
            known="[{\"id\":${MOCK_CREATED_ID:-77},\"description\":\"boucle doctor — orphan recovery\",\"variables\":[]}]"
          fi
          if [ "${MOCK_DETAIL_EMPTY:-}" = "true" ]; then
            return 0
          fi
          detail=""
          if [ -z "${MOCK_DETAIL_ERROR:-}" ]; then
            detail=$(printf "%s" "$known" | jq -c --argjson id "$route" ".[] | select(.id == \$id)" 2> /dev/null) || detail=""
            if [ -n "$detail" ] && [ "${MOCK_DETAIL_NO_VARIABLES:-}" = "true" ]; then
              detail=$(printf "%s" "$detail" | jq -c "del(.variables)")
            fi
          fi
          if [ -n "$detail" ]; then
            printf "%s\n" "$detail"
          else
            status="${MOCK_DETAIL_ERROR:-404 Not Found}"
            http_error "${status%% *}" "${status#* }"
          fi
          ;;
        *) http_error 404 "Not Found" ;;
      esac
    }
    eval "$(awk "/^ensure_doctor_schedule\\(\\) \\{/{p=1} p{print} p&&/^\\}/{exit}" bin/setup)"
    ensure_doctor_schedule "*/10 * * * *"
  '
}

@test "setup: creates the doctor schedule and its marker variable when none exists" {
  run_ensure_doctor_schedule MOCK_SCHEDULES="[]" MOCK_CREATED_ID=77
  assert_success
  assert_output --partial "PASS: doctor schedule"
  run grep -c -- '-X POST /projects/1/pipeline_schedules -f' "$SETUP_LOG"
  assert_output "1"
  run grep -c 'description=boucle doctor — orphan recovery' "$SETUP_LOG"
  assert_output "1"
  run grep -c '/pipeline_schedules/77/variables -f key=BOUCLE_DOCTOR_SCHEDULE -f value=true' "$SETUP_LOG"
  assert_output "1"
}

@test "setup: dry-run prints the creation and performs no forge write" {
  run_ensure_doctor_schedule MOCK_DRY_RUN=true MOCK_SCHEDULES="[]"
  assert_success
  assert_output --partial "[dry-run] glab api"
  run grep -c -- '-X POST' "$SETUP_LOG"
  assert_output "0"
}

@test "setup: a schedule that already carries the variable is left alone" {
  run_ensure_doctor_schedule \
    MOCK_SCHEDULES='[{"id":664,"description":"boucle doctor — orphan recovery","cron":"0 * * * *","variables":[{"key":"BOUCLE_DOCTOR_SCHEDULE","value":"true"}]}]'
  assert_success
  assert_output --partial "SKIP: doctor schedule (ID: 664) already carries BOUCLE_DOCTOR_SCHEDULE=true"
  run grep -c -- '-X POST' "$SETUP_LOG"
  assert_output "0"
}

@test "setup: the marker is read from the schedule detail, never from a /variables route" {
  run_ensure_doctor_schedule \
    MOCK_SCHEDULES='[{"id":664,"description":"boucle doctor — orphan recovery","variables":[{"key":"BOUCLE_DOCTOR_SCHEDULE","value":"true"}]}]'
  assert_success
  run grep -c 'api --hostname gitlab.example /projects/1/pipeline_schedules/664$' "$SETUP_LOG"
  assert_output "1"
  run grep -c -- '/pipeline_schedules/664/variables' "$SETUP_LOG"
  assert_output "0"
}

@test "setup: an unreadable schedule detail is reported, never treated as unmarked" {
  run_ensure_doctor_schedule \
    MOCK_SCHEDULES='[{"id":664,"description":"boucle doctor — orphan recovery"}]' \
    MOCK_DETAIL_ERROR="500 Internal Server Error"
  assert_success
  assert_output --partial "FAIL: doctor schedule (ID: 664): cannot tell whether it carries BOUCLE_DOCTOR_SCHEDULE=true"
  run grep -c -- '-X POST' "$SETUP_LOG"
  assert_output "0"
}

@test "setup: a detail that hides its variables is reported, never treated as unmarked" {
  run_ensure_doctor_schedule \
    MOCK_SCHEDULES='[{"id":664,"description":"boucle doctor — orphan recovery"}]' \
    MOCK_DETAIL_NO_VARIABLES=true
  assert_success
  assert_output --partial "FAIL: doctor schedule (ID: 664): cannot tell whether it carries BOUCLE_DOCTOR_SCHEDULE=true"
  assert_output --partial "Maintainer, an Owner or the schedule owner"
  run grep -c -- '-X POST' "$SETUP_LOG"
  assert_output "0"
}

@test "setup: an empty schedule detail is reported, never treated as unmarked" {
  run_ensure_doctor_schedule \
    MOCK_SCHEDULES='[{"id":664,"description":"boucle doctor — orphan recovery"}]' \
    MOCK_DETAIL_EMPTY=true
  assert_success
  assert_output --partial "FAIL: doctor schedule (ID: 664): cannot tell whether it carries BOUCLE_DOCTOR_SCHEDULE=true"
  run grep -c -- '-X POST' "$SETUP_LOG"
  assert_output "0"
}

@test "setup: a schedule with the doctor description but no variable is adopted, not duplicated" {
  run_ensure_doctor_schedule \
    MOCK_SCHEDULES='[{"id":664,"description":"boucle doctor — orphan recovery","cron":"0 * * * *","variables":[]}]'
  assert_success
  run grep -c -- '-X POST /projects/1/pipeline_schedules -f' "$SETUP_LOG"
  assert_output "0"
  run grep -c '/pipeline_schedules/664/variables -f key=BOUCLE_DOCTOR_SCHEDULE -f value=true' "$SETUP_LOG"
  assert_output "1"
}

# ── bin/doctor: the schedule check ─────────────────────────────────────────

# Loads doctor_schedule_check from bin/doctor and runs it with glab and the
# report helpers stubbed. Each report line goes to DOCTOR_LOG as <kind>: <text>.
run_doctor_schedule_check() {
  export DOCTOR_LOG="$BATS_TEST_TMPDIR/doctor.log"
  : > "$DOCTOR_LOG"
  # The function runs under bin/doctor's own shell options.
  run env -i PATH="$PATH" HOME="$BATS_TEST_TMPDIR" DOCTOR_LOG="$DOCTOR_LOG" "$@" bash -c '
    set -euo pipefail
    HOST=gitlab.example
    PROJECT_ID=1
    pass() { echo "pass: $1" >> "$DOCTOR_LOG"; }
    warn() { echo "warn: $1" >> "$DOCTOR_LOG"; }
    fail() { echo "fail: $1" >> "$DOCTOR_LOG"; }
    # glab prints the error body on stdout, the status on stderr, and exits 1.
    http_error() { printf "{\"error\":\"%s %s\"}" "$1" "$2"; echo "glab: HTTP $1" >&2; return 1; }
    # The double refuses what the real API refuses: the schedule list carries
    # no variables, GET /pipeline_schedules/<id>/variables is a 404, the
    # project variable 404s when unset, and the schedule detail alone returns
    # the variables of a schedule (from MOCK_SCHEDULES) — unless the account is not
    # allowed to see them (MOCK_DETAIL_NO_VARIABLES=true) or the detail is
    # unreadable (MOCK_DETAIL_ERROR="500 Internal Server Error").
    glab() {
      case "$*" in
        *"/variables/BOUCLE_DOCTOR_STRICT_SCHEDULE")
          if [ -n "${MOCK_STRICT_VAR:-}" ]; then
            printf "%s\n" "$MOCK_STRICT_VAR"
          else
            printf "{\"message\":\"404 Not Found\"}"
            echo "glab: HTTP 404" >&2
            return 1
          fi
          ;;
        *"/pipeline_schedules?per_page=100") printf "%s\n" "${MOCK_SCHEDULES:-[]}" | jq -c "map(del(.variables))" ;;
        *"/pipeline_schedules/"*"/variables") http_error 404 "Not Found" ;;
        *"/pipeline_schedules/"*)
          call="$*"
          route="${call##*/pipeline_schedules/}"
          detail=""
          if [ -z "${MOCK_DETAIL_ERROR:-}" ]; then
            detail=$(printf "%s" "${MOCK_SCHEDULES:-[]}" | jq -c --argjson id "$route" ".[] | select(.id == \$id)" 2> /dev/null) || detail=""
            if [ -n "$detail" ] && [ "${MOCK_DETAIL_NO_VARIABLES:-}" = "true" ]; then
              detail=$(printf "%s" "$detail" | jq -c "del(.variables)")
            fi
          fi
          if [ -n "$detail" ]; then
            printf "%s\n" "$detail"
          else
            status="${MOCK_DETAIL_ERROR:-404 Not Found}"
            http_error "${status%% *}" "${status#* }"
          fi
          ;;
        *) http_error 404 "Not Found" ;;
      esac
    }
    eval "$(awk "/^doctor_schedule_check\\(\\) \\{/{p=1} p{print} p&&/^\\}/{exit}" bin/doctor)"
    doctor_schedule_check
  '
}

@test "doctor: a strict mode with no marked schedule is reported as never running" {
  run_doctor_schedule_check \
    MOCK_STRICT_VAR='{"key":"BOUCLE_DOCTOR_STRICT_SCHEDULE","value":"true"}' \
    MOCK_SCHEDULES='[{"id":597,"description":"instagram","active":true,"variables":[]}]'
  assert_success
  run grep -c '^fail: .*never runs' "$DOCTOR_LOG"
  assert_output "1"
}

@test "doctor: other active schedules are reported when the strict mode is off" {
  run_doctor_schedule_check \
    MOCK_SCHEDULES='[{"id":597,"description":"instagram","active":true,"variables":[]},{"id":664,"description":"boucle doctor — orphan recovery","active":true,"variables":[{"key":"BOUCLE_DOCTOR_SCHEDULE","value":"true"}]}]'
  assert_success
  run grep -c '^pass: doctor schedule marked' "$DOCTOR_LOG"
  assert_output "1"
  run grep -c '^warn: 1 other active schedule' "$DOCTOR_LOG"
  assert_output "1"
}

@test "doctor: strict mode with a marked schedule reports no failure" {
  run_doctor_schedule_check \
    MOCK_STRICT_VAR='{"key":"BOUCLE_DOCTOR_STRICT_SCHEDULE","value":"true"}' \
    MOCK_SCHEDULES='[{"id":597,"description":"instagram","active":true,"variables":[]},{"id":664,"description":"boucle doctor — orphan recovery","active":true,"variables":[{"key":"BOUCLE_DOCTOR_SCHEDULE","value":"true"}]}]'
  assert_success
  run grep -c '^fail:' "$DOCTOR_LOG"
  assert_output "0"
  run grep -c '^pass: doctor schedule marked' "$DOCTOR_LOG"
  assert_output "1"
}

@test "doctor: schedules whose variables are hidden are counted apart, never as other schedules" {
  # The role gate applies to every schedule alike, so the double hides them all.
  run_doctor_schedule_check \
    MOCK_SCHEDULES='[{"id":597,"description":"instagram","active":true,"variables":[]},{"id":664,"description":"boucle doctor — orphan recovery","active":true,"variables":[{"key":"BOUCLE_DOCTOR_SCHEDULE","value":"true"}]}]' \
    MOCK_DETAIL_NO_VARIABLES=true
  assert_success
  run grep -c '^fail:' "$DOCTOR_LOG"
  assert_output "0"
  run grep -c '^pass: doctor schedule marked' "$DOCTOR_LOG"
  assert_output "0"
  run grep -c '^warn: 2 active schedule(s): variables unreadable with this token' "$DOCTOR_LOG"
  assert_output "1"
  run grep -c '^warn: .*run the doctor job' "$DOCTOR_LOG"
  assert_output "0"
}

@test "doctor: strict mode with a hidden mark reports no failure" {
  run_doctor_schedule_check \
    MOCK_STRICT_VAR='{"key":"BOUCLE_DOCTOR_STRICT_SCHEDULE","value":"true"}' \
    MOCK_SCHEDULES='[{"id":664,"description":"boucle doctor — orphan recovery","active":true}]' \
    MOCK_DETAIL_NO_VARIABLES=true
  assert_success
  run grep -c '^fail:' "$DOCTOR_LOG"
  assert_output "0"
  run grep -c '^warn: BOUCLE_DOCTOR_STRICT_SCHEDULE=true and no schedule could be confirmed' "$DOCTOR_LOG"
  assert_output "1"
}

@test "doctor: an unreadable schedule detail is reported, never read as unmarked" {
  run_doctor_schedule_check \
    MOCK_STRICT_VAR='{"key":"BOUCLE_DOCTOR_STRICT_SCHEDULE","value":"true"}' \
    MOCK_SCHEDULES='[{"id":664,"description":"boucle doctor — orphan recovery","active":true,"variables":[{"key":"BOUCLE_DOCTOR_SCHEDULE","value":"true"}]}]' \
    MOCK_DETAIL_ERROR="500 Internal Server Error"
  assert_success
  run grep -c '^fail:' "$DOCTOR_LOG"
  assert_output "0"
  run grep -c '^warn: 1 active schedule(s): variables unreadable with this token' "$DOCTOR_LOG"
  assert_output "1"
  run grep -c '^pass: doctor schedule marked' "$DOCTOR_LOG"
  assert_output "0"
}

@test "doctor: the doctor's own schedule alone is not worth a warning" {
  run_doctor_schedule_check \
    MOCK_SCHEDULES='[{"id":664,"description":"boucle doctor — orphan recovery","active":true,"variables":[{"key":"BOUCLE_DOCTOR_SCHEDULE","value":"true"}]}]'
  assert_success
  run grep -c '^warn:' "$DOCTOR_LOG"
  assert_output "0"
}
