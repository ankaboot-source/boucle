#!/usr/bin/env bats
# test/dispatch-interactive-mr.bats — the MR path must honour the loop opt-in
# (#350).
#
# The bug: the merge-request arms of boucle_ci_dispatch resolve the issue from
# the branch prefix alone (boucle/<iid>-<slug>) and then route unconditionally:
# update/reopen/unapproved → reviewer, close → worker, merge → catchup. An
# INTERACTIVE issue (harness-owned, no boucle label, no bot assignee) whose
# branch uses that naming convention therefore got a reviewer on every push
# and a catchup (audit note + boucle:merging + post-merge/e2e) on merge. On a
# consumer this produced seven reviewer dispatches and one catchup in an hour,
# saturating the self-hosted runners while the harness owned the issue.
#
# The issue path already gates entry (BOUCLE_ENTRY_MODE, boucle:triage label,
# bot assignment) and honours the opt-out tombstone; the MR path did not. The
# fix adds dispatch_issue_owned_by_loop and skips every MR action for an issue
# the loop does not own.
#
# These tests assert ABSENCE as much as presence: the defect was an action
# that must never happen, so a suite exercising only the happy path would
# pass against the buggy code. "negative control" tests fail on the pre-fix
# file.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  bats_require_minimum_version 1.5.0

  # shellcheck disable=SC2154 # BATS_TEST_DIRNAME is provided by bats
  REPO="$BATS_TEST_DIRNAME/.."
  TMP="$(mktemp -d)"
  export LOG="$TMP/actions.log"
  export PAYLOAD="$TMP/payload.json"
  export ISSUE_LABELS=""
  export ASSIGNEES='[]'
  export ISSUE_STATE="opened"
  export BOUCLE_HOME="$REPO"
  export BOUCLE_FORGE=gitlab
  export BOUCLE_BOT_USERNAME="up-bot"
  export BOUCLE_BOT_ID="999"
  export BOUCLE_TRIGGER_PAYLOAD="$PAYLOAD"
  : > "$LOG"

  # The pure predicate is exercised directly in the test shell; the end-to-end
  # cases re-source everything inside the stub harness.
  # shellcheck disable=SC1091
  source "$REPO/bin/forge/common.sh"
  # shellcheck disable=SC1091
  source "$REPO/lib/boucle.sh"
  # shellcheck disable=SC1091
  source "$REPO/lib/boucle-ci/dispatch.sh"

  # Stub harness: every collaborator records one line to $LOG so the tests can
  # assert that a role was NOT chained, not just that dispatch exited 0.
  cat > "$TMP/harness.sh" << 'HARNESS'
#!/usr/bin/env bash
# shellcheck disable=SC1091
source "$BOUCLE_HOME/bin/forge/common.sh"
# shellcheck disable=SC1091
source "$BOUCLE_HOME/lib/boucle.sh"
# shellcheck disable=SC1091
source "$BOUCLE_HOME/lib/boucle-ci/dispatch.sh"
# Stubs AFTER sourcing: lib/boucle.sh defines chain_to_role for real, and the
# tests must observe the routing decision, not perform it.
rec() { printf '%s\n' "$*" >> "$LOG"; }
forge_issue_labels_get() { rec "labels_get $1"; printf '%s\n' "$ISSUE_LABELS"; }
forge_issue_get() {
  rec "issue_get $1"
  printf '{"state":"%s","assignees":%s}\n' "$ISSUE_STATE" "$ASSIGNEES"
}
forge_issue_labels_set() { rec "labels_set $1 $2"; }
boucle_board_upsert() { rec "board_upsert"; }
chain_to_role() { rec "chain $1 $2"; }
boucle_interactive_done() { rec "interactive_done $1 ${2:-}"; return 0; }
forge_mr_lookup_by_branch() { rec "lookup $1 $2"; }
forge_branch_list() { rec "branch_list $1"; }
forge_issue_notes() { rec "notes $1"; printf '[]\n'; }
forge_issue_note() { rec "note $1"; }
boucle_ci_dispatch
HARNESS
  chmod +x "$TMP/harness.sh"
}

teardown() {
  rm -rf "$TMP"
}

mr_payload() {
  printf '{"object_kind":"merge_request","user":{"username":"tahrir"},"object_attributes":{"iid":565,"action":"%s","source_branch":"boucle/481-newsletter-up93-noisy-le-sec"}}\n' "$1" > "$PAYLOAD"
}

# ── dispatch_issue_owned_by_loop: the pure predicate ───────────────────

@test "owned: a boucle state label owns the issue" {
  forge_issue_labels_get() { printf 'boucle:review,boucle::status::bot\n'; }
  forge_issue_get() { printf '{"state":"opened","assignees":[]}\n'; }
  run dispatch_issue_owned_by_loop 481
  assert_success
}

@test "owned: a terminal boucle label still owns the issue (catchup stays idempotent)" {
  forge_issue_labels_get() { printf 'boucle:done\n'; }
  forge_issue_get() { printf '{"state":"closed","assignees":[]}\n'; }
  run dispatch_issue_owned_by_loop 481
  assert_success
}

@test "owned: bot assignment is the second opt-in, even without labels" {
  forge_issue_labels_get() { printf '\n'; }
  forge_issue_get() { printf '{"state":"opened","assignees":[{"username":"up-bot","id":999}]}\n'; }
  run dispatch_issue_owned_by_loop 481
  assert_success
}

@test "not owned: no boucle label and no bot assignee (interactive issue)" {
  forge_issue_labels_get() { printf '\n'; }
  forge_issue_get() { printf '{"state":"opened","assignees":[]}\n'; }
  run dispatch_issue_owned_by_loop 481
  assert_failure
}

@test "not owned: plain project labels are not an opt-in" {
  forge_issue_labels_get() { printf 'bug,enhancement\n'; }
  forge_issue_get() { printf '{"state":"opened","assignees":[{"username":"tahrir","id":1}]}\n'; }
  run dispatch_issue_owned_by_loop 481
  assert_failure
}

@test "not owned: a human assignee is not the bot (GitHub login shape)" {
  forge_issue_labels_get() { printf '\n'; }
  forge_issue_get() { printf '{"state":"opened","assignees":[{"login":"tahrir","id":1}]}\n'; }
  run dispatch_issue_owned_by_loop 481
  assert_failure
}

@test "owned: GitHub login shape of the bot assignee" {
  forge_issue_labels_get() { printf '\n'; }
  forge_issue_get() { printf '{"state":"opened","assignees":[{"login":"up-bot","id":999}]}\n'; }
  run dispatch_issue_owned_by_loop 481
  assert_success
}

@test "not owned: an empty iid never owns anything" {
  run dispatch_issue_owned_by_loop ""
  assert_failure
}

@test "not owned: a forge failure degrades to not-owned, never to owned" {
  forge_issue_labels_get() { return 1; }
  forge_issue_get() { return 1; }
  run dispatch_issue_owned_by_loop 481
  assert_failure
}

# ── guard shape: asserted against the real source ──────────────────────

@test "guard shape: the MR section gates on ownership before routing any action" {
  block=$(awk '/if \[ "\$OBJECT_KIND" = "merge_request" \]/{f=1} f{print} /case "\$MR_ACTION" in/{if(f)exit}' lib/boucle-ci/dispatch.sh)
  echo "$block" | grep -q 'dispatch_issue_owned_by_loop "\$MR_ISSUE_IID"' || {
    echo "ownership guard missing before the MR routing case:"
    echo "$block"
    return 1
  }
  echo "$block" | grep -q 'boucle_skip' || {
    echo "ownership guard must skip with a stated reason:"
    echo "$block"
    return 1
  }
}

@test "guard shape: the closed-issue guard still precedes the ownership guard" {
  # Terminal issues are skipped for their own stated reason (#35); the
  # ownership guard must not swallow that diagnosis.
  block=$(awk '/if \[ "\$OBJECT_KIND" = "merge_request" \]/{f=1} f{print} /case "\$MR_ACTION" in/{if(f)exit}' lib/boucle-ci/dispatch.sh)
  closed_line=$(echo "$block" | grep -n 'ISSUE_STATE" = "closed"' | head -1 | cut -d: -f1)
  owned_line=$(echo "$block" | grep -n 'dispatch_issue_owned_by_loop' | head -1 | cut -d: -f1)
  [ -n "$closed_line" ] && [ -n "$owned_line" ] && [ "$closed_line" -lt "$owned_line" ]
}

@test "negative control: the pre-fix unconditional reviewer chain is gone" {
  # Before #350 the update arm chained the reviewer with no ownership check.
  # The chain must now sit AFTER the ownership guard in source order.
  guard_line=$(grep -n 'if ! dispatch_issue_owned_by_loop "\$MR_ISSUE_IID"' lib/boucle-ci/dispatch.sh | head -1 | cut -d: -f1)
  chain_line=$(grep -n 'chain_to_role "\$MR_ISSUE_IID" "reviewer"' lib/boucle-ci/dispatch.sh | head -1 | cut -d: -f1)
  [ -n "$guard_line" ] && [ -n "$chain_line" ] && [ "$guard_line" -lt "$chain_line" ]
}

# ── end to end: dispatch on MR webhooks ────────────────────────────────

@test "negative control: MR update on an interactive issue chains no reviewer" {
  mr_payload update
  cd "$TMP" || return 1
  run bash "$TMP/harness.sh"
  assert_success
  assert_output --partial "skip:"
  run cat "$LOG"
  refute_output --partial "chain"
  refute_output --partial "interactive_done"
}

@test "MR update on a loop-owned issue still chains the reviewer" {
  export ISSUE_LABELS="boucle:review,boucle::status::bot"
  mr_payload update
  cd "$TMP" || return 1
  run bash "$TMP/harness.sh"
  assert_success
  run cat "$LOG"
  assert_output --partial "chain 481 reviewer"
}

@test "MR update on an issue owned by bot assignment chains the reviewer" {
  export ASSIGNEES='[{"username":"up-bot","id":999}]'
  mr_payload update
  cd "$TMP" || return 1
  run bash "$TMP/harness.sh"
  assert_success
  run cat "$LOG"
  assert_output --partial "chain 481 reviewer"
}

@test "MR merge on an interactive issue closes it via interactive housekeeping (no catchup chain)" {
  mr_payload merge
  cd "$TMP" || return 1
  run bash "$TMP/harness.sh"
  assert_success
  assert_output --partial "closing via interactive housekeeping"
  run cat "$LOG"
  assert_output --partial "interactive_done 481 565"
  refute_output --partial "chain"
}

@test "MR merge on an interactive issue the forge already closed still runs the housekeeping (#467)" {
  # A closing keyword in the MR description makes the forge close the issue
  # ~1s after the merge, before this webhook lands. The merge action is
  # exempt from the closed-issue guard, and the housekeeping MUST still be
  # called: it is the only path that posts the evidence note and deletes the
  # branches (the note itself is asserted once in test/boucle-done.bats).
  export ISSUE_STATE="closed"
  mr_payload merge
  cd "$TMP" || return 1
  run bash "$TMP/harness.sh"
  assert_success
  run cat "$LOG"
  assert_output --partial "interactive_done 481 565"
  refute_output --partial "chain"
}

@test "MR merge on a loop-owned issue still chains catchup" {
  export ISSUE_LABELS="boucle:approval"
  mr_payload merge
  cd "$TMP" || return 1
  run bash "$TMP/harness.sh"
  assert_success
  run cat "$LOG"
  assert_output --partial "chain 481 catchup"
}

@test "negative control: MR close on an interactive issue chains no worker" {
  mr_payload close
  cd "$TMP" || return 1
  run bash "$TMP/harness.sh"
  assert_success
  assert_output --partial "skip:"
  run cat "$LOG"
  refute_output --partial "chain"
  refute_output --partial "interactive_done"
}

@test "MR update on a tombstoned (opted-out) issue chains no reviewer" {
  # The tombstone removes the boucle labels; with no bot assignee the issue
  # reads as not owned, so the MR path stays out exactly like the issue path.
  export ISSUE_LABELS=""
  export ASSIGNEES='[{"username":"tahrir","id":1}]'
  mr_payload update
  cd "$TMP" || return 1
  run bash "$TMP/harness.sh"
  assert_success
  assert_output --partial "skip:"
  run cat "$LOG"
  refute_output --partial "chain"
}
