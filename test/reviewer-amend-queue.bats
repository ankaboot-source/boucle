#!/usr/bin/env bats
# test/reviewer-amend-queue.bats — the reviewer's terminal label transition
# must not clobber a human amend queued at boucle:todo.
#
# A human comment on the ISSUE at boucle:review is routed by dispatch to the
# worker: dispatch sets boucle:todo + boucle::status::bot and chains an
# amend-worker (dispatch.sh review/approval branch). If the reviewer job that
# was already running then writes its terminal label (PASS → boucle:approval),
# it overwrites boucle:todo; the queued worker starts and refuses to run (the
# label-state guard in worker.sh only accepts boucle:todo / boucle:working),
# so the human's comment is silently lost.
#
# The guard re-reads the LIVE labels at the transition site. When
# boucle:todo is present it preserves the queue (skips the label write) and
# lets the queued amend-worker take over; the verdict is still posted. Without
# a queued amend the transition is unchanged.
#
# These tests drive boucle_ci_reviewer() through the PASS branch with every
# collaborator stubbed, mirroring test/reviewer-approval-notice.bats.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  bats_require_minimum_version 1.5.0

  REPO="$BATS_TEST_DIRNAME/.."
  TMP="$(mktemp -d)"
  export REPO
  export LOG="$TMP/actions.log"
  export ISSUE_NOTES_JSON="$TMP/issue-notes.json"
  export ISSUE_LABELS_FILE="$TMP/issue-labels"
  mkdir -p "$TMP/ws" "$TMP/home/bin" "$TMP/cache"
  : > "$LOG"
  printf '[]\n' > "$ISSUE_NOTES_JSON"
  # The normal mid-review state: no human amend queued.
  printf 'boucle:review,boucle::status::bot\n' > "$ISSUE_LABELS_FILE"

  # Stub executables invoked through "$BOUCLE_HOME"/bin/<name>.
  local script
  for script in build-evidence-pack fetch-issue-attachments fetch-mr-attachments describe-images jc collapse-duplicate-notes; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP/home/bin/$script"
    chmod +x "$TMP/home/bin/$script"
  done

  export BOUCLE_HOME="$TMP/home"
  export BOUCLE_WORKSPACE="$TMP/ws"
  export BOUCLE_STATE_CACHE="$TMP/cache"
  export BOUCLE_FORGE=gitlab
  export BOUCLE_DEFAULT_BRANCH=master
  export BOUCLE_DEPLOY_URL_REGEX='https?://[^ )]+'
  export BOUCLE_ISSUE=432
  export BOUCLE_ITERATION=1
  export BOUCLE_MAX_ITERATIONS=5
  export MR_IID=517
  export MR_HEAD="abcdef1234567890abcdef1234567890abcdef12"

  # A harness rather than inline `bash -c` quoting: the PASS branch calls ~20
  # collaborators and the tests assert on the recorded call order, which needs
  # real files. `set -e` mirrors the job runner (bin/boucle-ci).
  cat > "$TMP/harness.sh" << 'HARNESS'
#!/usr/bin/env bash
set -eo pipefail

rec() { printf '%s\n' "$*" >> "$LOG"; }

forge_mr_lookup_by_branch() {
  case "$2" in
    opened) printf '%s\n' "$MR_IID" ;;
    *) printf '' ;;
  esac
}
forge_mr_get() {
  printf '{"description":"Preview: https://preview.example.test","web_url":"https://forge.example.test/group/proj/-/merge_requests/%s","diff_refs":{"base_sha":"1111111111111111111111111111111111111111","head_sha":"%s"}}\n' \
    "$MR_IID" "$MR_HEAD"
}
forge_mr_notes() {
  printf '[{"id":900,"body":"<!-- boucle:verdict v=1 role=reviewer sha=%s -->\\nVERDICT: PASS","author":{"username":"up-bot"},"system":false}]\n' \
    "${MR_HEAD:0:7}"
}
forge_mr_note_update() { rec "mr_note_update $1 $2"; return 0; }
forge_mr_note() { rec "mr_note $1"; }
forge_issue_get() { printf '{"description":"issue body","state":"open"}\n'; }
forge_issue_labels_get() { cat "$ISSUE_LABELS_FILE"; }
forge_issue_notes() { cat "$ISSUE_NOTES_JSON"; }
# Mirror the forge layer's stamp (bin/forge/common.sh): every issue note gets
# the agent marker appended when it is absent.
stamp_agent_marker() {
  case "$1" in
    *'<!-- boucle:agent -->'*) printf '%s' "$1" ;;
    *) printf '%s\n\n<!-- boucle:agent -->' "$1" ;;
  esac
}
forge_issue_note() {
  local body
  body=$(stamp_agent_marker "$2")
  rec "issue_note $1"
  printf '%s\n=====\n' "$body" >> "$LOG.notes"
  jq --arg b "$body" \
    '. + [{id: (length + 100), body: $b, system: false, author: {username: "up-bot"}}]' \
    "$ISSUE_NOTES_JSON" > "$ISSUE_NOTES_JSON.tmp" \
    && mv "$ISSUE_NOTES_JSON.tmp" "$ISSUE_NOTES_JSON"
  return 0
}
forge_mr_assign() { rec "mr_assign $1 $2"; }
forge_mr_approvals() { printf 'false\n'; }
forge_trigger_role() { rec "trigger $1 $2"; }
forge_mr_ref() { printf 'MR !%s' "$1"; }
forge_mr_term() { printf 'MR'; }
forge_mr_approve_instruction() { printf 'click the **Approve** button on'; }
set_boucle_label() { rec "label $2 $3"; }
resolve_reporter_id() { printf '42\n'; }
boucle_health_outcome() { rec "health $2 $3"; }
boucle_board_upsert() { rec board; }
boucle_mono_user() { return 1; }
boucle_is_screenshot_review_effective() { return 1; }
boucle_is_diff_review() { return 1; }
job_link() { printf ' (job)'; }
close_issue() { rec "close $1"; }
chain_to_role() { rec "chain $2"; }

# shellcheck source=/dev/null
source "$REPO/lib/boucle-ci/reviewer.sh"
# Override AFTER sourcing: reviewer.sh defines the real implementation.
boucle_collect_mr_images() { return 0; }
boucle_ci_reviewer
HARNESS

  export TMP
}

teardown() {
  rm -rf "$TMP"
}

run_reviewer() {
  run bash "$TMP/harness.sh"
}

# ── The guard ──────────────────────────────────────────────────────────────

@test "PASS while a human amend is queued at boucle:todo preserves the queue" {
  printf 'boucle:todo,boucle::status::bot\n' > "$ISSUE_LABELS_FILE"

  run_reviewer
  assert_success
  assert_output --partial "Amend-in-flight detected"
  assert_output --partial "Preserving the amend queue"

  # The terminal transition is skipped: no boucle:approval write.
  run grep -qF -- "label boucle:approval" "$LOG"
  assert_failure

  # The verdict still went out: the MR verdict note was amended, and the PASS
  # branch did not abort (the approval notice still posts).
  run grep -qF -- "mr_note_update 517 900" "$LOG"
  assert_success
  run grep -qF -- "issue_note 432" "$LOG"
  assert_success
}

@test "PASS without a queued amend still transitions to boucle:approval" {
  run_reviewer
  assert_success
  refute_output --partial "Amend-in-flight detected"

  run grep -qF -- "label boucle:approval boucle::status::human" "$LOG"
  assert_success
}
