#!/usr/bin/env bats
# test/reviewer-approval-notice.bats — the reviewer PASS path MUST post the
# approval request on the ISSUE, not only as a suffix on the MR verdict note.
#
# Incident: on a consumer, issue #432 reached boucle:approval after a reviewer
# PASS, and the human author wrote on the issue "je ne trouve pas … à
# valider". From the ISSUE, nothing said a merge request was waiting for her
# approval: the only traces were bare system notes ("mentioned in merge
# request !510 / !517"), a label flip and an assignee change. The "✅ Ready to
# merge … assigned to you for approval" instruction existed only on the MR
# verdict comment.
#
# These tests drive boucle_ci_reviewer() through the PASS branch with every
# collaborator stubbed, and assert the issue note's content, its idempotence
# (a reviewer re-run must not duplicate it, but a PASS for another MR must
# post), and its fail-open contract (a failed post never fails the job).

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  bats_require_minimum_version 1.5.0

  REPO="$BATS_TEST_DIRNAME/.."
  TMP="$(mktemp -d)"
  export REPO
  export LOG="$TMP/actions.log"
  export ISSUE_NOTES_JSON="$TMP/issue-notes.json"
  export ISSUE_NOTES_TEXT="$TMP/issue-notes.txt"
  export MR_NOTE_TEXT="$TMP/mr-notes.txt"
  export NOTE_RC_FILE="$TMP/note-rc"
  mkdir -p "$TMP/ws" "$TMP/home/bin" "$TMP/cache"
  : > "$LOG"
  : > "$ISSUE_NOTES_TEXT"
  : > "$MR_NOTE_TEXT"
  printf '[]\n' > "$ISSUE_NOTES_JSON"
  printf '0\n' > "$NOTE_RC_FILE"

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
  export MONO_USER=0
  export MR_NOTE_UPDATE_RC=0
  export MR_APPROVED=false

  # A harness rather than inline `bash -c` quoting: the PASS branch calls ~20
  # collaborators and the tests assert on note bodies and call order, which
  # needs real files. `set -e` mirrors the job runner (bin/boucle-ci), so an
  # unguarded failed forge write would abort here exactly as it would in CI.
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
forge_mr_note_update() {
  rec "mr_note_update $1 $2"
  printf '%s\n=====\n' "$3" >> "$MR_NOTE_TEXT"
  return "${MR_NOTE_UPDATE_RC:-0}"
}
forge_mr_note() { rec "mr_note $1"; }
forge_issue_get() { printf '{"description":"issue body","state":"open"}\n'; }
forge_issue_labels_get() { printf 'boucle:review\n'; }
forge_issue_notes() { cat "$ISSUE_NOTES_JSON"; }
# Mirror the forge layer's stamp (bin/forge/common.sh): every issue note gets
# the agent marker appended when it is absent. This is what makes the
# "approval marker is the last line" assertion faithful to production.
stamp_agent_marker() {
  case "$1" in
    *'<!-- boucle:agent -->'*) printf '%s' "$1" ;;
    *) printf '%s\n\n<!-- boucle:agent -->' "$1" ;;
  esac
}
forge_issue_note() {
  local rc iid="$1" body
  rc=$(cat "$NOTE_RC_FILE" 2> /dev/null || echo 0)
  body=$(stamp_agent_marker "$2")
  rec "issue_note $iid"
  if [ "${rc:-0}" -eq 0 ]; then
    printf '%s\n=====\n' "$body" >> "$ISSUE_NOTES_TEXT"
    jq --arg b "$body" \
      '. + [{id: (length + 100), body: $b, system: false, author: {username: "up-bot"}}]' \
      "$ISSUE_NOTES_JSON" > "$ISSUE_NOTES_JSON.tmp" \
      && mv "$ISSUE_NOTES_JSON.tmp" "$ISSUE_NOTES_JSON"
  fi
  return "${rc:-0}"
}
forge_mr_assign() { rec "mr_assign $1 $2"; }
forge_mr_approvals() { printf '%s\n' "${MR_APPROVED:-false}"; }
forge_trigger_role() { rec "trigger $1 $2"; }
forge_mr_ref() { printf 'MR !%s' "$1"; }
forge_mr_term() { printf 'MR'; }
forge_mr_approve_instruction() {
  if [ "${MONO_USER:-0}" = 1 ]; then
    printf 'react with 👍 on the reviewer **PASS** comment for'
  else
    printf 'click the **Approve** button on'
  fi
}
set_boucle_label() { rec "label $2 $3"; }
resolve_reporter_id() { printf '42\n'; }
boucle_health_outcome() { rec "health $2 $3"; }
boucle_board_upsert() { rec board; }
boucle_mono_user() { [ "${MONO_USER:-0}" = 1 ]; }
boucle_is_screenshot_review_effective() { return 1; }
boucle_is_diff_review() { return 1; }
job_link() { printf ' (job)'; }
close_issue() { rec "close $1"; }
chain_to_role() { rec "chain $2"; }

# shellcheck source=/dev/null
source "$REPO/lib/boucle-ci/reviewer.sh"
# Override AFTER sourcing: reviewer.sh defines the real implementation.
boucle_collect_mr_images() { return 0; }
# Keep these tests focused on the approval notice: the page-check battery
# has its own suite and must not post an unrelated issue note here.
boucle_review_page_check() { return 0; }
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

# count_in <file> <fixed string> — number of occurrences, 0 when absent.
count_in() {
  grep -c -F -- "$2" "$1" 2> /dev/null || true
}

# ── The fix ────────────────────────────────────────────────────────────────

@test "PASS posts the approval request on the issue (verdict, MR link, approve instruction, marker)" {
  run_reviewer
  assert_success
  assert_output --partial "Posted approval notice on issue #432"

  [ "$(count_in "$ISSUE_NOTES_TEXT" '✅ Reviewer verdict: **PASS**. MR !517 is ready to merge.')" -eq 1 ]
  [ "$(count_in "$ISSUE_NOTES_TEXT" '[MR !517](https://forge.example.test/group/proj/-/merge_requests/517)')" -eq 1 ]
  [ "$(count_in "$ISSUE_NOTES_TEXT" 'click the **Approve** button on')" -eq 1 ]
  [ "$(count_in "$ISSUE_NOTES_TEXT" 'has been assigned to you for approval')" -eq 1 ]
  [ "$(count_in "$ISSUE_NOTES_TEXT" '<!-- boucle:approval-notice v=1 mr=517 -->')" -eq 1 ]

  # The marker ends the note, on its own line (it is the machine contract).
  [ "$(awk '/^=====$/ { if (prev != "") print prev; exit } { prev = $0 }' "$ISSUE_NOTES_TEXT")" = '<!-- boucle:approval-notice v=1 mr=517 -->' ]
}

@test "PASS keeps the existing behaviours: MR assigned, label flipped, verdict note amended" {
  run_reviewer
  assert_success

  run grep -qF -- "mr_assign 517 42" "$LOG"
  assert_success
  run grep -qF -- "label boucle:approval boucle::status::human" "$LOG"
  assert_success
  run grep -qF -- "mr_note_update 517 900" "$LOG"
  assert_success
  [ "$(count_in "$MR_NOTE_TEXT" '✅ **Ready to merge.**')" -eq 1 ]
  [ "$(count_in "$MR_NOTE_TEXT" 'https://forge.example.test/group/proj/-/merge_requests/517')" -eq 1 ]
}

@test "a second PASS for the same MR does not duplicate the issue note" {
  run_reviewer
  assert_success
  run_reviewer
  assert_success
  assert_output --partial "Approval notice already present on issue #432 for MR !517"

  [ "$(count_in "$ISSUE_NOTES_TEXT" '<!-- boucle:approval-notice v=1 mr=517 -->')" -eq 1 ]
  [ "$(count_in "$LOG" 'issue_note 432')" -eq 1 ]
}

@test "a PASS for a different MR iid still posts a new issue note" {
  run_reviewer
  assert_success
  export MR_IID=518
  run_reviewer
  assert_success

  [ "$(count_in "$ISSUE_NOTES_TEXT" '<!-- boucle:approval-notice v=1 mr=517 -->')" -eq 1 ]
  [ "$(count_in "$ISSUE_NOTES_TEXT" '<!-- boucle:approval-notice v=1 mr=518 -->')" -eq 1 ]
  [ "$(count_in "$LOG" 'issue_note 432')" -eq 2 ]
}

@test "a marker whose iid is only a prefix (mr=51 vs mr=517) does not suppress the post" {
  jq '. + [{id: 1, body: "<!-- boucle:approval-notice v=1 mr=51 -->", system: false}]' \
    "$ISSUE_NOTES_JSON" > "$ISSUE_NOTES_JSON.tmp" && mv "$ISSUE_NOTES_JSON.tmp" "$ISSUE_NOTES_JSON"

  run_reviewer
  assert_success
  [ "$(count_in "$ISSUE_NOTES_TEXT" '<!-- boucle:approval-notice v=1 mr=517 -->')" -eq 1 ]
}

@test "a failed issue-note post logs a warning and never fails the reviewer job" {
  printf '1\n' > "$NOTE_RC_FILE"
  run_reviewer
  assert_success
  assert_output --partial "[boucle] WARN: approval notice could not be posted on issue #432"

  [ "$(count_in "$ISSUE_NOTES_TEXT" '<!-- boucle:approval-notice v=1 mr=517 -->')" -eq 0 ]
  # The rest of the PASS path still ran: verdict note amended, label flipped.
  run grep -qF -- "mr_note_update 517 900" "$LOG"
  assert_success
  run grep -qF -- "label boucle:approval boucle::status::human" "$LOG"
  assert_success
}

@test "mono-user PASS keeps the approval-request marker on the MR note only" {
  export MONO_USER=1
  run_reviewer
  assert_success

  # The issue note carries the distinct approval-notice marker and the
  # mono-user instruction (reaction on the MR verdict comment), never the
  # doctor-polled approval-request marker.
  [ "$(count_in "$ISSUE_NOTES_TEXT" '<!-- boucle:approval-notice v=1 mr=517 -->')" -eq 1 ]
  [ "$(count_in "$ISSUE_NOTES_TEXT" 'react with 👍 on the reviewer **PASS** comment for')" -eq 1 ]
  run grep -qF -- 'boucle:approval-request' "$ISSUE_NOTES_TEXT"
  assert_failure

  # Unchanged existing behaviour: the emoji-poll marker stays on the MR note.
  [ "$(count_in "$MR_NOTE_TEXT" '<!-- boucle:approval-request v=1 -->')" -eq 1 ]
  # And mono-user never triggers the native-approval race recovery.
  run grep -qF -- "trigger" "$LOG"
  assert_failure
}
