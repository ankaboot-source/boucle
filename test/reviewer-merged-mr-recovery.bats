#!/usr/bin/env bats
# test/reviewer-merged-mr-recovery.bats — the reviewer's "no open MR" recovery
# path (lib/boucle-ci/reviewer.sh, boucle_ci_reviewer) for issue #246.
#
# The bug: when the issue sits at boucle:review and no OPEN MR exists on
# boucle/<iid>, the merged branch asserted completion — boucle:done +
# close_issue — on the sole existence of a merged MR. A merged MR proves the
# code landed, not that the issue's scope is complete, and that shortcut
# bypassed all three coverage gates the loop normally requires (the reviewer
# agent's per-criterion verdict, the mechanical obligations gate, and e2e's
# production check, which is the only place the normal flow closes an issue).
# On a consumer a 7-objective issue was closed right after objective 2 merged.
#
# The fix routes to post-merge instead of deciding, matching doctor.sh,
# merger.sh and catchup.sh, which all say "do NOT close + boucle:done
# directly" for the same situation.
#
# These tests therefore assert ABSENCE as much as presence: the defect was an
# action that must never happen, so a suite that only exercised the new happy
# path would also pass against the buggy code and prove nothing. Tests tagged
# "negative control" are the ones that fail on the pre-fix file.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  bats_require_minimum_version 1.5.0

  REPO="$BATS_TEST_DIRNAME/.."
  TMP="$(mktemp -d)"
  export LOG="$TMP/actions.log"
  export NOTES="$TMP/notes.log"
  export WORKSPACE="$TMP/ws"
  mkdir -p "$WORKSPACE"
  : > "$LOG"
  : > "$NOTES"

  # Recovery-path inputs, overridable per test.
  export OPEN_IID=""          # no open MR — that is what triggers the recovery
  export MERGED_IID=""        # GitLab: state=merged lookup hits
  export CLOSED_IID=""        # GitHub: merged PRs surface as state=closed
  export CLOSED_STATE="closed"
  export CLOSED_MERGED_AT="null"
  export ISSUE_LABELS="boucle:review"
  export CHAIN_RC=0
  export NOTE_RC=0
  export BOUCLE_ISSUE="120"
  export REPO

  # A stub harness rather than inline `bash -c` quoting: the recovery block
  # calls ten collaborators and the tests assert on the order and absence of
  # their calls, which needs a real log rather than a single captured stdout.
  cat > "$TMP/harness.sh" << 'HARNESS'
#!/usr/bin/env bash
# Every stub records one line to $LOG; note bodies go to $NOTES.
rec() { printf '%s\n' "$*" >> "$LOG"; }

# Best-effort call in boucle_ci_reviewer; a nonexistent BOUCLE_HOME makes it
# fail silently exactly as it does in CI when the pack is unavailable.
export BOUCLE_HOME="$WORKSPACE/no-such-boucle-home"

forge_mr_lookup_by_branch() {
  rec "lookup $2"
  case "$2" in
    opened) printf '%s\n' "$OPEN_IID" ;;
    merged) printf '%s\n' "$MERGED_IID" ;;
    closed) printf '%s\n' "$CLOSED_IID" ;;
  esac
}
forge_mr_get() {
  rec "mr_get $1"
  if [ -n "$MERGED_IID" ] && [ "$1" = "$MERGED_IID" ]; then
    printf '{"state":"merged"}\n'
  else
    printf '{"state":"%s","merged_at":%s}\n' "$CLOSED_STATE" "$CLOSED_MERGED_AT"
  fi
}
forge_mr_term() { printf 'MR'; }
forge_mr_ref() { printf 'MR !%s' "$1"; }
forge_issue_labels_get() { printf '%s\n' "$ISSUE_LABELS"; }
forge_issue_note() {
  rec "note $1"
  printf '%s\n---\n' "$2" >> "$NOTES"
  return "$NOTE_RC"
}
set_boucle_label() { rec "label $2 $3"; }
close_issue() { rec "CLOSE_ISSUE $1"; }
chain_to_role() { rec "chain $2"; return "$CHAIN_RC"; }
boucle_board_upsert() { rec "board_upsert"; }
job_link() { printf ' (job)'; }

# shellcheck source=/dev/null
source "$REPO/lib/boucle-ci/reviewer.sh"
boucle_ci_reviewer
HARNESS
}

teardown() {
  rm -rf "$TMP"
}

recovery() {
  run bash "$TMP/harness.sh"
}

logged() { grep -qF -- "$1" "$LOG"; }
noted() { grep -qF -- "$1" "$NOTES"; }

# ── The fix ────────────────────────────────────────────────────────────────

@test "merged MR (GitLab shape) routes to post-merge instead of closing" {
  MERGED_IID=158 recovery
  assert_success
  logged "label boucle:merging boucle::status::bot"
  logged "chain post-merge"
}

@test "merged MR (GitHub shape: closed + merged_at) routes the same way" {
  # GitHub has no state=merged filter — a merged PR arrives through the closed
  # lookup and is recognised by .merged_at. The recovery must behave identically.
  CLOSED_IID=159 CLOSED_MERGED_AT='"2026-12-01T09:00:00Z"' recovery
  assert_success
  logged "label boucle:merging boucle::status::bot"
  logged "chain post-merge"
}

@test "the GitHub shape resolves the MR iid for the note (not an empty ref)" {
  # MERGED_IID is empty here, so the iid must come from CLOSED_IID — an
  # unset-fallback bug would print "MR !" with no number.
  CLOSED_IID=159 CLOSED_MERGED_AT='"2026-12-01T09:00:00Z"' recovery
  assert_success
  noted "MR !159 is merged"
  run grep -qF 'MR ! is merged' "$NOTES"
  assert_failure
}

@test "negative control: a merged MR never reaches close_issue" {
  # Fails on the pre-fix file, which called close_issue unconditionally here.
  MERGED_IID=158 recovery
  run grep -qF 'CLOSE_ISSUE' "$LOG"
  assert_failure
}

@test "negative control: a merged MR never writes boucle:done" {
  MERGED_IID=158 recovery
  run grep -qF 'boucle:done' "$LOG"
  assert_failure
}

@test "negative control: the consumer-visible false-success wording is gone" {
  # This exact sentence closed a 7-objective issue after objective 2.
  MERGED_IID=158 recovery
  run grep -qF 'Marked boucle:done and closed' "$NOTES"
  assert_failure
}

@test "the recovery note says a merged MR is not a scope check" {
  MERGED_IID=158 recovery
  noted "proves the code landed, not that this issue's scope is complete"
}

@test "chain failure escalates to boucle:human rather than a silent done" {
  MERGED_IID=158 CHAIN_RC=1 recovery
  assert_failure
  logged "label boucle:human boucle::status::human"
  noted "post-merge chain could not be triggered"
  run grep -qF 'CLOSE_ISSUE' "$LOG"
  assert_failure
}

@test "an unpostable recovery note aborts with no state change at all" {
  # Lesson #59: note FIRST. If it cannot be posted, nothing may move — a muted
  # transition is unrecoverable, a retry is not.
  MERGED_IID=158 NOTE_RC=1 recovery
  assert_failure
  run grep -qE '^(label|chain|CLOSE_ISSUE|board_upsert)' "$LOG"
  assert_failure
}

@test "issue #34 loop-break: the recovery never leaves the issue at boucle:review" {
  # The whole point of this path is to move the issue OFF boucle:review, else
  # the doctor re-triggers the reviewer every 5 minutes forever.
  MERGED_IID=158 recovery
  logged "label boucle:merging boucle::status::bot"
  MERGED_IID=158 CHAIN_RC=1 recovery
  logged "label boucle:human boucle::status::human"
  run grep -qF 'boucle:review' "$LOG"
  assert_failure
}

@test "the board is refreshed after the merged-MR recovery (lesson #97)" {
  MERGED_IID=158 recovery
  logged "board_upsert"
}

# ── Unchanged neighbouring branches (regression guards) ────────────────────

@test "closed-not-merged at boucle:review still settles to done + close" {
  # Hardened after its own incident; the fix must not touch it.
  CLOSED_IID=160 CLOSED_MERGED_AT=null ISSUE_LABELS="boucle:review" recovery
  logged "CLOSE_ISSUE 120"
  logged "label boucle:done boucle::status::done"
}

@test "closed-not-merged while queued for work leaves the issue open" {
  CLOSED_IID=160 CLOSED_MERGED_AT=null ISSUE_LABELS="boucle:todo" recovery
  assert_success
  run grep -qF 'CLOSE_ISSUE' "$LOG"
  assert_failure
}

@test "no MR at all escalates to boucle:human without closing" {
  recovery
  assert_failure
  logged "label boucle:human boucle::status::human"
  run grep -qF 'CLOSE_ISSUE' "$LOG"
  assert_failure
}
