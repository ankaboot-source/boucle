#!/usr/bin/env bats
# test/fewer-writes.bats — #375: a state transition is one issue update where
# the forge allows it, a no-op intake job writes no metrics heartbeat, and an
# issue that never entered the loop publishes no metrics row from the close
# webhook.
#
# Each of these writes used to come back as a webhook or a git push the loop
# then had to process.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  export BOUCLE_HOME="$PWD"
  export BOUCLE_FORGE=gitlab
  # The close-path collector runs in the test shell itself.
  # shellcheck disable=SC1091
  source bin/forge/common.sh
  # shellcheck disable=SC1091
  source lib/boucle.sh
  # shellcheck disable=SC1091
  source lib/boucle-ci/dispatch.sh
}

# ── GitLab: labels and assignee in one request ────────────────────────────

# Runs the GitLab backend with its two transports stubbed, as strict as the
# real tools: `glab api` rejects a flag it does not know (it has no
# --data-urlencode) and records only an accepted request; `curl` records
# every call. Both record to one log, one request per line. The label
# listing comes from MOCK_LABELS.
run_gitlab_labels_set() {
  log="$BATS_TEST_TMPDIR/requests.log"
  : > "$log"
  run env -i PATH="$PATH" BOUCLE_HOME="$PWD" LOG="$log" MOCK_LABELS="${MOCK_LABELS:-}" "$@" bash -c '
    source "$BOUCLE_HOME/bin/forge/gitlab.sh"
    forge_issue_labels_get() { printf "%s\n" "$MOCK_LABELS"; }
    forge_issue_assign() { curl -s -o /dev/null -X PUT "https://h/issues/$1" --data-urlencode "assignee_ids[]=$2"; }
    glab() {
      case "$*" in *--data-urlencode*) return 1 ;; esac
      printf "GLAB %s\n" "$*" >> "$LOG"
    }
    curl() { printf "CURL %s\n" "$*" >> "$LOG"; }
    forge_issue_labels_set 7 "frontend,boucle:todo,boucle::status::bot" 42
  '
}

@test "gitlab labels_set: labels and assignee ride one request" {
  MOCK_LABELS="frontend,boucle:triage"
  run_gitlab_labels_set
  assert_success
  run wc -l < "$log"
  assert_output "1"
  run grep -c 'assignee_ids\[\]=42' "$log"
  assert_output "1"
  run grep -c 'labels=frontend,boucle:todo,boucle::status::bot' "$log"
  assert_output "1"
}

@test "gitlab labels_set: labels already present still assigns the issue" {
  MOCK_LABELS="frontend,boucle:todo,boucle::status::bot"
  run_gitlab_labels_set
  assert_success
  run wc -l < "$log"
  assert_output "1"
  run grep -c 'assignee_ids\[\]=42' "$log"
  assert_output "1"
  refute_output --partial "labels="
}

@test "gitlab labels_set: no assignee keeps the historical single-purpose request" {
  MOCK_LABELS="frontend"
  log="$BATS_TEST_TMPDIR/glab.log"
  : > "$log"
  run env -i PATH="$PATH" BOUCLE_HOME="$PWD" LOG="$log" bash -c '
    source bin/forge/gitlab.sh
    forge_issue_labels_get() { printf "frontend\n"; }
    glab() {
      case "$*" in *--data-urlencode*) return 1 ;; esac
      printf "GLAB %s\n" "$*" >> "$LOG"
    }
    curl() { printf "CURL %s\n" "$*" >> "$LOG"; }
    forge_issue_labels_set 7 "frontend,boucle:todo"
  '
  assert_success
  run grep -c '^GLAB .*labels=frontend,boucle:todo$' "$log"
  assert_output "1"
  refute_output --partial "assignee_ids"
}

@test "github labels_set: an assignee is applied after the labels, even when the labels do not change" {
  run env -i PATH="$PATH" BOUCLE_HOME="$PWD" bash -c '
    source bin/forge/github.sh
    forge_issue_labels_get() { printf "frontend,boucle:todo\n"; }
    _gh_api_silent() { echo "PUT $*"; }
    forge_issue_assign() { echo "ASSIGN $2"; }
    forge_issue_labels_set 7 "boucle:todo,frontend" alice
  '
  assert_success
  refute_output --partial "PUT"
  assert_output --partial "ASSIGN alice"
}

# ── set_boucle_label ─────────────────────────────────────────────────────

# Runs set_boucle_label with the forge primitives stubbed; the stubs record
# their arguments so the test asserts the calls, not a grep of the source.
run_set_boucle_label() {
  run env -i PATH="$PATH" BOUCLE_HOME="$PWD" "$@" bash -c '
    source lib/boucle.sh
    boucle_mono_user() { [ "${MOCK_MONO:-false}" = true ]; }
    forge_issue_labels_get() { printf "%s\n" "${MOCK_LABELS:-boucle:triage}"; }
    forge_issue_labels_set() { printf "LABELS_SET %s|%s|%s\n" "$1" "$2" "$3"; }
    forge_issue_assign() { printf "ASSIGN %s\n" "$2"; }
    resolve_reporter_id() { printf "%s\n" "${MOCK_REPORTER_ID:-}"; }
    boucle_notify() { :; }
    boucle_board_upsert() { :; }
    boucle_metrics_publish() { :; }
    set_boucle_label 10 "$MOCK_NEW" "$MOCK_GROSS"
  '
}

@test "set_boucle_label: the bot is passed to the label write as the assignee, not assigned in a second call" {
  run_set_boucle_label MOCK_NEW=boucle:todo MOCK_GROSS=boucle::status::bot BOUCLE_BOT_ID=42
  assert_success
  assert_output --partial "|42"
  refute_output --partial "ASSIGN"
}

@test "set_boucle_label: the human reporter is passed as the assignee on the human side" {
  run_set_boucle_label MOCK_NEW=boucle:spec-review MOCK_GROSS=boucle::status::human BOUCLE_BOT_ID=42 MOCK_REPORTER_ID=99
  assert_success
  assert_output --partial "|99"
}

@test "set_boucle_label: mono-user mode writes labels with no assignee at all" {
  run_set_boucle_label MOCK_NEW=boucle:todo MOCK_GROSS=boucle::status::bot MOCK_MONO=true BOUCLE_BOT_ID=42
  assert_success
  # The third field — the assignee — is empty.
  run grep -c 'boucle:todo|$' <<< "$output"
  assert_output "1"
  refute_output --partial "ASSIGN"
}

# ── The intake job writes no heartbeat ───────────────────────────────────

dispatcher_block() {
  awk '/^case "\$STAGE" in/,/^esac$/' bin/boucle-ci
}

# The arms of `case "$STAGE"` in bin/boucle-ci, run as the script runs them
# (errexit and unset-variable checking on). FUNC stands for the stage.
run_dispatcher_arm() {
  dir="$BATS_TEST_TMPDIR/dispatcher-arm"
  rm -rf "$dir"
  mkdir -p "$dir"
  local markers="$1" func="$2" job_id="$3"
  run bash -c "
    cd '$dir' || exit 1
    set -euo pipefail
    for marker in $markers; do : > "\$marker"; done
    STAGE=dispatch FUNC=$func BOUCLE_JOB_ID=$job_id
    boucle_metrics_heartbeat() { echo "HB:\$1"; }
    $(dispatcher_block)
    echo 'STAGE-RAN'
  "
}

@test "dispatcher: a dispatch that no-ops writes no heartbeat" {
  run_dispatcher_arm .boucle-noop true 123
  assert_success
  assert_output ""
}

@test "dispatcher: a dispatch that wrote the work marker heartbeats afterwards" {
  run_dispatcher_arm .boucle-issue true 123
  assert_success
  assert_output "HB:dispatch"
}

@test "dispatcher: a dispatch that failed keeps its exit status and writes no heartbeat" {
  run_dispatcher_arm "" false 123
  assert_failure
  assert_output ""
}

@test "dispatcher: a dispatch that requested work and then no-oped for this pipeline still heartbeats" {
  # The bot-assigned route writes the work marker and ends with dispatch_noop.
  run_dispatcher_arm ".boucle-issue .boucle-noop" true 123
  assert_success
  assert_output "HB:dispatch"
}

@test "dispatcher: the stage runs with errexit on inside the script's capture" {
  # A stage command that fails must stop the stage: with errexit disabled it
  # would run to the end and exit 0.
  dir="$BATS_TEST_TMPDIR/dispatcher-errexit"
  rm -rf "$dir"
  mkdir -p "$dir"
  run bash -c "
    cd '$dir' || exit 1
    set -euo pipefail
    STAGE=dispatch
    FUNC=stage_that_fails_midway
    BOUCLE_JOB_ID=123
    stage_that_fails_midway() { false; echo 'CONTINUED AFTER A FAILURE'; }
    boucle_metrics_heartbeat() { echo "HB:\$1"; }
    $(dispatcher_block)
  "
  assert_failure
  refute_output --partial "CONTINUED AFTER A FAILURE"
}

@test "dispatcher: a local dispatch never heartbeats" {
  run_dispatcher_arm "" true 0
  assert_success
  assert_output "STAGE-RAN"
}

# ── The close webhook publishes nothing for an issue outside the loop ────

metrics_repo() {
  METRICS_ORIGIN="$1.git"
  METRICS_WORK="$1"
  git init -q --bare "$METRICS_ORIGIN"
  git init -q "$METRICS_WORK"
  git -C "$METRICS_WORK" remote add origin "$METRICS_ORIGIN"
}

@test "close path: an issue with no boucle label publishes nothing from the close webhook" {
  cd "$BATS_TEST_TMPDIR" || return 1
  metrics_repo "$BATS_TEST_TMPDIR/close-unlabelled"
  cd "$METRICS_WORK" || return 1
  export BOUCLE_WORKSPACE="$METRICS_WORK"
  # shellcheck disable=SC2317
  forge_issue_labels_get() { echo ""; }
  run dispatch_metrics_close_reconcile 45
  assert_success
  assert_output --partial "no boucle label"
  run bash -c "git --git-dir='$METRICS_ORIGIN' rev-parse --verify boucle/metrics 2>&1 || echo ABSENT"
  assert_output --partial "ABSENT"
  cd "$BATS_TEST_DIRNAME/.." || true
}

@test "close path: an issue the loop finished is still published from the close webhook" {
  cd "$BATS_TEST_TMPDIR" || return 1
  metrics_repo "$BATS_TEST_TMPDIR/close-done"
  cd "$METRICS_WORK" || return 1
  export BOUCLE_WORKSPACE="$METRICS_WORK"
  # shellcheck disable=SC2317
  forge_issue_labels_get() { echo "boucle:done,boucle::status::bot"; }
  run dispatch_metrics_close_reconcile 46
  assert_success
  run git --git-dir="$METRICS_ORIGIN" show "boucle/metrics:metrics.jsonl"
  assert_success
  assert_output --partial '"issue":"46"'
  cd "$BATS_TEST_DIRNAME/.." || true
}
