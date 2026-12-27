#!/usr/bin/env bats
# test/doctor-branch-cleanup.bats — the doctor's stale-branch sweep keeps
# branches of OPEN issues (#395).
#
# The sweep lists boucle/* branches and looks for an open MR. "No open MR"
# is not staleness: a branch pushed for an OPEN issue is work in progress
# (a worker lane before its MR exists, an interactive lane between push and
# PR) and must never be deleted by the doctor. Only a CLOSED issue with no
# open MR is swept. An unknown issue state (empty/API failure) is kept,
# fail-safe: an unreachable forge never deletes work.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  bats_require_minimum_version 1.5.0

  export BOUCLE_HOME="$PWD"
  # shellcheck disable=SC1091
  source lib/boucle-ci/doctor.sh
  unset BOUCLE_DOCTOR_BRANCH_CLEANUP

  TMP="$BATS_TEST_TMPDIR"
  export TMP
  export CALLS="$TMP/calls"
  : > "$CALLS"
  unset FIXTURE_BRANCHES FIXTURE_OPEN_MR FIXTURE_ISSUE_STATE FIXTURE_ISSUE_MODE

  rec() { printf '%s\n' "$*" >> "$CALLS"; }
  forge_branch_list() {
    rec "branch_list $1"
    printf '%s\n' "${FIXTURE_BRANCHES:-boucle/77-x}"
  }
  forge_mr_lookup_by_branch() {
    rec "mr_lookup $1 $2"
    if [ "${FIXTURE_OPEN_MR:-0}" = "1" ]; then
      printf '900\n'
    fi
  }
  forge_issue_get() {
    rec "issue_get $1"
    case "${FIXTURE_ISSUE_MODE:-state}" in
      fail) return 1 ;;
      empty) return 0 ;;
      *) printf '{"state":"%s"}\n' "${FIXTURE_ISSUE_STATE:-open}" ;;
    esac
  }
  forge_branch_delete() {
    rec "branch_delete $1"
  }
}

# cleanup_run calls the extracted sweep and exposes the global it sets, so
# the assertion on CLEANUP_COUNT happens inside the same subshell as the call.
cleanup_run() {
  boucle_doctor_branch_cleanup || return 1
  printf 'CLEANUP_COUNT=%s\n' "$CLEANUP_COUNT"
}

assert_called() {
  if ! grep -qxF "$1" "$CALLS"; then
    echo "expected call: $1"
    echo "recorded calls:"
    cat "$CALLS"
    return 1
  fi
}

refute_called() {
  if grep -qxF "$1" "$CALLS"; then
    echo "unexpected call: $1"
    echo "recorded calls:"
    cat "$CALLS"
    return 1
  fi
}

refute_called_prefix() {
  if grep -q "^$1" "$CALLS"; then
    echo "unexpected call matching: $1"
    echo "recorded calls:"
    cat "$CALLS"
    return 1
  fi
}

assert_call_count() {
  local prefix="$1" expected="$2" actual
  actual=$(grep -c "^$prefix" "$CALLS" || true)
  if [ "$actual" -ne "$expected" ]; then
    echo "expected $expected call(s) matching '$prefix', got $actual"
    echo "recorded calls:"
    cat "$CALLS"
    return 1
  fi
}

@test "1: an open issue's branch with no open MR is kept" {
  export FIXTURE_BRANCHES="boucle/77-x"
  export FIXTURE_ISSUE_STATE="open"
  run cleanup_run
  assert_success
  refute_called "branch_delete boucle/77-x"
  assert_output --partial "Kept branch boucle/77-x"
  assert_output --partial "(issue #77 is open, not closed)"
}

@test "2: a GitLab opened issue's branch with no open MR is kept" {
  export FIXTURE_BRANCHES="boucle/77-x"
  export FIXTURE_ISSUE_STATE="opened"
  run cleanup_run
  assert_success
  refute_called "branch_delete boucle/77-x"
  assert_output --partial "Kept branch boucle/77-x"
  assert_output --partial "opened"
}

@test "3: a closed issue's branch with no open MR is deleted" {
  export FIXTURE_BRANCHES="boucle/77-x"
  export FIXTURE_ISSUE_STATE="closed"
  run cleanup_run
  assert_success
  assert_called "branch_delete boucle/77-x"
  assert_output --partial "Deleted stale branch boucle/77-x"
  assert_output --partial "CLEANUP_COUNT=1"
}

@test "4: an open MR keeps the branch and skips the issue fetch" {
  export FIXTURE_BRANCHES="boucle/77-x"
  export FIXTURE_OPEN_MR="1"
  export FIXTURE_ISSUE_STATE="open"
  run cleanup_run
  assert_success
  refute_called "branch_delete boucle/77-x"
  refute_called_prefix "issue_get "
  assert_called "mr_lookup boucle/77 opened"
}

@test "5: an unreachable forge keeps the branch and logs unknown state" {
  export FIXTURE_BRANCHES="boucle/77-x"

  # forge_issue_get exits 1 and prints nothing.
  export FIXTURE_ISSUE_MODE="fail"
  run cleanup_run
  assert_success
  refute_called "branch_delete boucle/77-x"
  assert_output --partial "Kept branch boucle/77-x"
  assert_output --partial "unknown"

  # forge_issue_get succeeds but prints nothing.
  : > "$CALLS"
  export FIXTURE_ISSUE_MODE="empty"
  run cleanup_run
  assert_success
  refute_called "branch_delete boucle/77-x"
  assert_output --partial "Kept branch boucle/77-x"
  assert_output --partial "unknown"
}

@test "6: BOUCLE_DOCTOR_BRANCH_CLEANUP=false never lists branches" {
  export FIXTURE_BRANCHES="boucle/77-x"
  export FIXTURE_ISSUE_STATE="closed"
  export BOUCLE_DOCTOR_BRANCH_CLEANUP="false"
  run cleanup_run
  assert_success
  refute_called_prefix "branch_list "
  refute_called_prefix "branch_delete "
  refute_output --partial "Scanning for stale"
}

@test "7: a non-numeric boucle/* branch (boucle/metrics) is skipped" {
  export FIXTURE_BRANCHES=$'boucle/77-x\nboucle/metrics'
  export FIXTURE_ISSUE_STATE="closed"
  run cleanup_run
  assert_success
  assert_called "branch_delete boucle/77-x"
  refute_called_prefix "branch_delete boucle/metrics"
  refute_called_prefix "mr_lookup boucle/metrics"
  refute_called_prefix "issue_get metrics"
}

@test "8: two branches — open kept, closed swept, CLEANUP_COUNT counts only deletions" {
  export FIXTURE_BRANCHES=$'boucle/77-x\nboucle/78-y'
  forge_issue_get() {
    rec "issue_get $1"
    case "$1" in
      77) printf '{"state":"open"}\n' ;;
      78) printf '{"state":"closed"}\n' ;;
      *) printf '{"state":"open"}\n' ;;
    esac
  }
  run cleanup_run
  assert_success
  assert_called "branch_delete boucle/78-y"
  refute_called_prefix "branch_delete boucle/77"
  assert_call_count "branch_delete " 1
  assert_output --partial "CLEANUP_COUNT=1"
}

@test "9: boucle_ci_doctor calls the sweep and accounts for its deletions" {
  # A refactor could drop the call and leave the sweep dead while the
  # behavioural tests above stay green: pin the call site and the
  # RECOVERED accounting that consumes the global it sets.
  run grep -nE '^\s+boucle_doctor_branch_cleanup' lib/boucle-ci/doctor.sh
  assert_success

  run grep -nF 'RECOVERED=$((RECOVERED + CLEANUP_COUNT))' lib/boucle-ci/doctor.sh
  assert_success
}
