#!/usr/bin/env bats
# test/update-cadence.bats — #374: the engine self-update is not re-checked
# by every job, and a fresh upstream commit is allowed to settle.
#
# Measured on a consumer: about 1 500 engine jobs each asked GitHub whether
# the engine had changed, and 14 `chore(boucle): auto-update` pushes landed
# in 10 days — up to 4 in 41 minutes — each starting a full push pipeline.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  export BOUCLE_HOME="$PWD"
  source bin/update
  # Defined AFTER the source: bin/update loads the forge backend, which
  # defines the real ones.
  # shellcheck disable=SC2317
  forge_ci_var_get() { printf '%s' "${MOCK_LAST_CHECK:-}"; }
  # shellcheck disable=SC2317
  forge_ci_var_set() { printf '%s=%s\n' "$1" "$2" >> "${STAMP_LOG:-/dev/null}"; }
}

# ── The interval ───────────────────────────────────────────────────────────

@test "update: a CI run checks when no previous check was recorded" {
  CI_JOB_ID=101 MOCK_LAST_CHECK="" run update_check_is_limited 1700000000
  assert_failure
  assert_output ""
}

@test "update: a CI run that checked 10 minutes ago does not check again" {
  CI_JOB_ID=101 MOCK_LAST_CHECK=$((1700000000 - 600)) run update_check_is_limited 1700000000
  assert_success
}

@test "update: a CI run that checked two hours ago checks again" {
  CI_JOB_ID=101 MOCK_LAST_CHECK=$((1700000000 - 7200)) run update_check_is_limited 1700000000
  assert_failure
  assert_output ""
}

@test "update: a manual local run is never rate-limited" {
  unset CI_JOB_ID BOUCLE_JOB_ID
  MOCK_LAST_CHECK=$((1700000000 - 10)) run update_check_is_limited 1700000000
  assert_failure
  assert_output ""
}

@test "update: a non-numeric interval falls back to one hour" {
  CI_JOB_ID=101 BOUCLE_UPDATE_MIN_INTERVAL=often MOCK_LAST_CHECK=$((1700000000 - 2400)) run update_check_is_limited 1700000000
  assert_success
}

@test "update: an interval of 0 disables the limit" {
  CI_JOB_ID=101 BOUCLE_UPDATE_MIN_INTERVAL=0 MOCK_LAST_CHECK=$((1700000000 - 10)) run update_check_is_limited 1700000000
  assert_failure
  assert_output ""
}

@test "update: the check is recorded in BOUCLE_UPDATE_LAST_CHECK" {
  STAMP_LOG="$BATS_TEST_TMPDIR/stamp.log"
  : > "$STAMP_LOG"
  run env -i PATH="$PATH" BOUCLE_HOME="$PWD" STAMP_LOG="$STAMP_LOG" bash -c '
    source bin/update
    forge_ci_var_set() { printf "%s=%s\n" "$1" "$2" >> "$STAMP_LOG"; }
    update_stamp_check 1700000000
  '
  assert_success
  run cat "$STAMP_LOG"
  assert_output "BOUCLE_UPDATE_LAST_CHECK=1700000000"
}

# ── The settle delay ──────────────────────────────────────────────────────

@test "update: a dev tip 5 minutes old has not settled" {
  run commit_is_settled "2026-12-25T10:05:00Z" "$(date -u -d '2026-12-25T10:10:00Z' +%s)" 1800
  assert_failure
  assert_output ""
}

@test "update: a dev tip 2 hours old has settled" {
  run commit_is_settled "2026-12-25T08:10:00Z" "$(date -u -d '2026-12-25T10:10:00Z' +%s)" 1800
  assert_success
}

@test "update: BOUCLE_UPDATE_SETTLE=0 applies a tip at once" {
  run commit_is_settled "2026-12-25T10:09:00Z" "$(date -u -d '2026-12-25T10:10:00Z' +%s)" 0
  assert_success
}

@test "update: an unreadable commit date never blocks an update" {
  run commit_is_settled "not a date" 1700000000 1800
  assert_success
}

# Runs main() with the forge and network functions stubbed, and reports
# whether the engine content was replaced.
run_update_main() {
  run env -i PATH="$PATH" HOME="$BATS_TEST_TMPDIR" BOUCLE_HOME="$PWD" APPLIED_MARK="$APPLIED_MARK" "$@" bash -c '
    source bin/update
    get_mode() { echo "${MOCK_MODE:-dev}"; }
    get_current_version() { echo old; }
    get_upstream_version() { echo new; }
    get_upstream_commit_date() { echo "${MOCK_TIP_DATE:-}"; }
    forge_ci_var_get() { printf "%s" "${MOCK_LAST_CHECK:-}"; }
    forge_ci_var_set() { :; }
    download_and_extract() { touch "$APPLIED_MARK"; return 0; }
    propagate_consumer_root_files() { :; }
    untrack_prompt_overlay() { :; }
    stage_engine_sync() { return 1; }
    git() { :; }
    main
  '
}

@test "update: dev mode applies nothing to a tip younger than the settle delay" {
  APPLIED_MARK="$BATS_TEST_TMPDIR/applied"
  rm -f "$APPLIED_MARK"
  export APPLIED_MARK
  run_update_main MOCK_TIP_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  assert_success
  assert_output --partial "younger than BOUCLE_UPDATE_SETTLE"
  [ ! -f "$APPLIED_MARK" ]
}

@test "update: dev mode applies a tip that has settled" {
  APPLIED_MARK="$BATS_TEST_TMPDIR/applied"
  rm -f "$APPLIED_MARK"
  export APPLIED_MARK
  run_update_main MOCK_TIP_DATE="$(date -u -d '2 hours ago' +%Y-%m-%dT%H:%M:%SZ)"
  assert_success
  [ -f "$APPLIED_MARK" ]
}

@test "update: a CI run inside the interval does not even ask upstream" {
  APPLIED_MARK="$BATS_TEST_TMPDIR/applied"
  export APPLIED_MARK
  run_update_main CI_JOB_ID=101 MOCK_LAST_CHECK=$(( $(date +%s) - 60 ))
  assert_success
  assert_output --partial "self-update check skipped"
  refute_output --partial "update available"
}

# ── Where the check runs ───────────────────────────────────────────────────

@test "gitlab pipeline: the intake job does not run the self-update, the other jobs do" {
  run python3 - <<'PY'
import yaml

doc = yaml.safe_load(open(".gitlab-ci.yml"))
before = "\n".join(step if isinstance(step, str) else " ".join(step.get("script", [])) for step in doc["default"]["before_script"])
checks = [line for line in before.splitlines() if 'bash "$BOUCLE_HOME/bin/update"' in line]
print("update calls:", len(checks))
print("intake excluded:", '"${CI_JOB_NAME:-}" != "dispatch"' in before)
PY
  assert_success
  assert_output --partial "update calls: 1"
  assert_output --partial "intake excluded: True"
}

@test "github workflow: the dispatch job no longer runs the self-update" {
  run python3 - <<'PY'
import yaml

doc = yaml.safe_load(open(".github/workflows/boucle.yml"))
steps = doc["jobs"]["dispatch"]["steps"]
import re

calls = [s for s in steps if re.search(r"^\s*bash \"\$PWD/\.boucle/bin/update\"", s.get("run") or "", re.M)]
print("dispatch steps calling bin/update:", len(calls))
PY
  assert_success
  assert_output "dispatch steps calling bin/update: 0"
}

@test "github workflow: the self-update guard reads the repository variable" {
  run python3 - <<'PY'
import re
import yaml

doc = yaml.safe_load(open(".github/workflows/boucle.yml"))
env = doc.get("env", {})
print("mapped:", env.get("BOUCLE_UPDATE_DISABLE"))
text = open(".github/workflows/boucle.yml").read()
guards = len(re.findall(r'\$\{BOUCLE_UPDATE_DISABLE:-false\}', text))
print("guards:", guards > 0)
PY
  assert_success
  assert_output --partial 'mapped: ${{ vars.BOUCLE_UPDATE_DISABLE || '"'"'false'"'"' }}'
  assert_output --partial "guards: True"
}
