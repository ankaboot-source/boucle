#!/usr/bin/env bats
# test/reviewer-violations.bats — the reviewer verdict names the lessons whose
# ❌ the work reproduces, and CI records the declaration on the reviewer
# health row.
#
# A `Violated lessons:` line right after `VERDICT:` is the reviewer-declared
# half of the lesson admission check. Ids: e<N> engine lesson, l<N> this
# repository's own; a bare number is an engine id. `none` means declared with
# no violation; an absent line (or an empty verdict) means undeclared — an
# unmeasured run, never a clean one.
#
# These tests drive boucle_ci_reviewer() with every collaborator stubbed and
# assert the reviewer health row (role|violated|declared) the stub records.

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

  # A harness rather than inline `bash -c` quoting: the verdict branches call
  # ~20 collaborators and the tests assert on the verdict body posted and on
  # the health row, which needs real files. `set -e` mirrors the job runner
  # (bin/boucle-ci).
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
# the verdict body is prepared per test; __SHA__ is replaced with the MR head
forge_mr_notes() {
  if [ -s "$TMP/posted" ]; then
    jq -Rs '[{id: 900, body: ., system: false, author: {username: "up-bot"}}]' < "$TMP/posted"
  elif [ -f "$TMP/verdict.json" ]; then
    cat "$TMP/verdict.json"
  else
    printf '[]\n'
  fi
}
forge_mr_note_update() {
  rec "mr_note_update $1 $2"
  printf '%s\n=====\n' "$3" >> "$MR_NOTE_TEXT"
  return "${MR_NOTE_UPDATE_RC:-0}"
}
forge_mr_note() { printf '%s' "$2" > "$TMP/posted"; }
forge_issue_get() { printf '{"description":"issue body","state":"open"}\n'; }
forge_issue_labels_get() { printf 'boucle:review\n'; }
forge_issue_notes() { cat "$ISSUE_NOTES_JSON"; }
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
boucle_health_outcome() {
  printf '%s|%s|%s\n' "$2" "$5" "$6" >> "$LOG.health"
  rec "health $2 $3"
}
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

# write_verdict <body> — prepare the reviewer verdict note. __SHA__ is
# replaced with the short MR head (what the agent posts in the marker).
write_verdict() {
  local body="$1"
  body="${body//__SHA__/${MR_HEAD:0:7}}"
  jq -n --arg body "$body" \
    '[{id: 900, body: $body, system: false, author: {username: "up-bot"}}]' \
    > "$TMP/verdict.json"
}

reviewer_health_line() {
  tail -1 "$TMP/actions.log.health" 2> /dev/null || true
}

MARKER='<!-- boucle:verdict v=1 role=reviewer sha=__SHA__ -->'

# ── The declaration ────────────────────────────────────────────────────────

@test "a Violated lessons line records the ids on the reviewer row" {
  printf -v body '%s\nVERDICT: FAIL\nViolated lessons: e12, l3' "$MARKER"
  write_verdict "$body"

  run_reviewer
  assert_success
  [ "$(reviewer_health_line)" = "reviewer|e12,l3|true" ]
}

@test "no Violated lessons line is an undeclared run" {
  printf -v body '%s\nVERDICT: FAIL' "$MARKER"
  write_verdict "$body"

  run_reviewer
  assert_success
  [ "$(reviewer_health_line)" = "reviewer||false" ]
}

@test "Violated lessons: none is a declared run" {
  printf -v body '%s\nVERDICT: PASS\nViolated lessons: none' "$MARKER"
  write_verdict "$body"

  run_reviewer
  assert_success
  [ "$(reviewer_health_line)" = "reviewer||true" ]
}

@test "bare numbers are engine ids" {
  printf -v body '%s\nVERDICT: FAIL\nViolated lessons: 12, 3' "$MARKER"
  write_verdict "$body"

  run_reviewer
  assert_success
  [ "$(reviewer_health_line)" = "reviewer|e12,e3|true" ]
}

@test "an indented or lower-case line is ignored" {
  printf -v body '%s\nVERDICT: FAIL\n Violated lessons: e12\nviolated lessons: e12' "$MARKER"
  write_verdict "$body"

  run_reviewer
  assert_success
  [ "$(reviewer_health_line)" = "reviewer||false" ]
}

@test "an empty verdict is undeclared even when the comment holds the line" {
  # Foreign SHA: the marker is not this MR head's verdict, so no verdict is
  # accepted — and a comment that still holds the line must NOT be read as a
  # declaration.
  printf '%s\nVERDICT: FAIL\nViolated lessons: e12' \
    '<!-- boucle:verdict v=1 role=reviewer sha=0123456789abcdef0123456789abcdef01234567 -->' \
    | jq -Rs '[{id: 900, body: ., system: false, author: {username: "up-bot"}}]' \
    > "$TMP/verdict.json"

  run_reviewer
  assert_failure
  assert_output --partial "REJECTED foreign-SHA verdict"
  [ "$(reviewer_health_line)" = "reviewer||false" ]
  run grep -qF -- "health reviewer no-verdict" "$LOG"
  assert_success
}

@test "the first Violated lessons line wins" {
  printf -v body '%s\nVERDICT: FAIL\nViolated lessons: e12\nViolated lessons: e99' "$MARKER"
  write_verdict "$body"

  run_reviewer
  assert_success
  [ "$(reviewer_health_line)" = "reviewer|e12|true" ]
}

@test "a recovered verdict carries the line that follows VERDICT in the log" {
  mkdir -p "$TMP/ws/.boucle-state/$BOUCLE_ISSUE"
  cat > "$TMP/ws/.boucle-state/$BOUCLE_ISSUE/agent-output.log" << EOF
<!-- boucle:verdict v=1 role=reviewer sha=$MR_HEAD -->
VERDICT: FAIL
Violated lessons: e12
- [ ] 🔴 x
EOF

  run_reviewer
  assert_success
  [ "$(cat "$TMP/posted")" = "$(printf '<!-- boucle:verdict v=1 role=reviewer sha=%s -->\nVERDICT: FAIL\nViolated lessons: e12' "$MR_HEAD")" ]
  [ "$(reviewer_health_line)" = "reviewer|e12|true" ]
}
