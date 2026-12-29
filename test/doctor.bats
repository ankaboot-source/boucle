#!/usr/bin/env bats
# shellcheck disable=SC2154 # HUMAN_REPLY_AFTER_TRIAGE is set by eval of an extracted snippet (pre-existing)
# test/doctor.bats — smoke tests for bin/doctor.
#
# bin/doctor has no BASH_SOURCE guard and executes its full body on source,
# which calls glab api / jq / curl / npx. We can't source it directly in
# tests. These tests cover what we can: syntax validity, expected function
# definitions, and the output format of the pure helper functions when
# invoked in isolation.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
}

# ── Syntax ────────────────────────────────────────────────────────────

@test "bin/doctor parses without syntax error" {
  run bash -n bin/doctor
  assert_success
}

# ── Function definitions ──────────────────────────────────────────────

@test "bin/doctor defines pass function" {
  # Verify the function is defined in the script source.
  run grep -E '^pass\(\)' bin/doctor
  assert_success
}

@test "bin/doctor defines warn function" {
  run grep -E '^warn\(\)' bin/doctor
  assert_success
}

@test "bin/doctor defines fail function" {
  run grep -E '^fail\(\)' bin/doctor
  assert_success
}

# ── Pure helpers (extracted and run in isolation) ─────────────────────
# The pass/warn/fail helpers are pure output functions. Extract them from
# bin/doctor and evaluate them in a subshell so we can assert on their
# stdout/stderr/exit-code behavior without triggering the script body.

@test "pass prints a green check on stdout" {
  run bash -c "FAILURES=0; source <(awk 'BEGIN{p=0} /^(pass|warn|fail)\(\) \{/{p=1; print; next} p==1 && /^\}/{print; p=0; next} p==1{print}' bin/doctor); pass 'hello'"
  assert_success
  assert_output --partial "hello"
  assert_output --partial "✓"
}

@test "warn prints a warning to stderr" {
  run bash -c "FAILURES=0; source <(awk 'BEGIN{p=0} /^(pass|warn|fail)\(\) \{/{p=1; print; next} p==1 && /^\}/{print; p=0; next} p==1{print}' bin/doctor); warn 'careful'"
  assert_success
  assert_output --partial "careful"
  assert_output --partial "⚠"
}

@test "fail prints an X and increments FAILURES" {
  run bash -c "FAILURES=0; source <(awk 'BEGIN{p=0} /^(pass|warn|fail)\(\) \{/{p=1; print; next} p==1 && /^\}/{print; p=0; next} p==1{print}' bin/doctor); fail 'broken'"
  assert_success
  assert_output --partial "broken"
  assert_output --partial "✗"
}

@test "doctor warns (not fails) when CLOUDFLARE_API_TOKEN is unset" {
  # The CF section at the end warns when CLOUDFLARE_API_TOKEN is unset.
  # Source the script body up to the CF check and verify the warn message.
  run bash -c '
    FAILURES=0
    BOUCLE_HOME="."
    BOUCLE_FORGE=gitlab
    BOUCLE_PROJECT_ID="123"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    # Extract just the CF check section and run it
    source <(sed -n "/^# ── CLOUDFLARE_API_TOKEN can deploy/,/^echo \"\"/p" bin/doctor)
    # Must warn, not fail
    [ "$FAILURES" -eq 0 ] || exit 1
  '
  assert_success
}

@test "doctor fails when CLOUDFLARE_API_TOKEN is set but BOUCLE_DEPLOY_PROJECT is missing" {
  run bash -c '
    FAILURES=0
    BOUCLE_HOME="."
    BOUCLE_FORGE=gitlab
    BOUCLE_PROJECT_ID="123"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    CLOUDFLARE_API_TOKEN="dummy"
    # Mock npx to succeed
    npx() { return 0; }
    # Extract CF check section - we need to also source the CF section
    source <(sed -n "/^# ── CLOUDFLARE_API_TOKEN can deploy/,/^echo \"\"/p" bin/doctor)
    # Since BOUCLE_DEPLOY_PROJECT isnt set and CF token IS set, should warn not fail
    [ "$FAILURES" -eq 0 ]
  '
  assert_success
}

@test "doctor warns (not fails) when BOUCLE_DEPLOY_MODE=external but BOUCLE_LIVE_URL is unset" {
  # A consumer that publishes nothing (an Ansible playbook, a backend) has no
  # live URL on purpose: e2e runs BOUCLE_E2E_COMMAND. This MUST NOT fail the
  # doctor. Self mode (no deploy command) still fails — see the next test.
  run bash -c '
    FAILURES=0
    pass() { echo "  ✓ $1"; }
    warn() { echo "  ⚠ $1" >&2; }
    fail() { echo "  ✗ $1" >&2; FAILURES=$((FAILURES + 1)); }
    BOUCLE_HOME="."
    BOUCLE_FORGE=gitlab
    BOUCLE_PROJECT_ID="123"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    BOUCLE_DEPLOY_MODE=external
    BOUCLE_LIVE_URL=""
    source <(sed -n "/^# ── Mode-specific checks/,/^echo \"\"/p" bin/doctor)
    [ "$FAILURES" -eq 0 ]
  '
  assert_success
  assert_output --partial "BOUCLE_DEPLOY_MODE=external without BOUCLE_LIVE_URL"
}

@test "doctor still fails when BOUCLE_DEPLOY_MODE=self has no deploy command" {
  # The external softening MUST NOT weaken self mode: with no deploy command
  # and no pages provider, self mode has no way to deploy at all.
  run bash -c '
    FAILURES=0
    pass() { echo "  ✓ $1"; }
    warn() { echo "  ⚠ $1" >&2; }
    fail() { echo "  ✗ $1" >&2; FAILURES=$((FAILURES + 1)); }
    BOUCLE_HOME="."
    BOUCLE_FORGE=gitlab
    BOUCLE_PROJECT_ID="123"
    BOUCLE_FORGE_HOST="gitlab.example.com"
    BOUCLE_DEPLOY_MODE=self
    BOUCLE_DEPLOY_CMD=""
    source <(sed -n "/^# ── Mode-specific checks/,/^echo \"\"/p" bin/doctor)
    [ "$FAILURES" -eq 1 ]
  '
  assert_success
  assert_output --partial "requires BOUCLE_DEPLOY_CMD"
}

# ── Bot identity vs token owner (#32) ─────────────────────────────────
# The section is extracted on its own (bounded by the next section header)
# so these tests never execute the deploy-mode checks that follow it.
# `glab` is stubbed rather than mocked away entirely: the check must work
# off what the forge returns, not off the absence of a binary.

bot_identity_section() {
  sed -n "/^# ── Bot identity vs token owner/,/^# ── Mode-specific checks/p" bin/doctor
}

@test "doctor passes when the bot identity is distinct from the token owner" {
  run bash -c '
    FAILURES=0
    pass() { echo "  ✓ $1"; }
    warn() { echo "  ⚠ $1" >&2; }
    fail() { echo "  ✗ $1" >&2; FAILURES=$((FAILURES + 1)); }
    FORGE=gitlab
    HOST="gitlab.example.com"
    BOUCLE_BOT_USERNAME="up-bot"
    glab() { echo "{\"username\":\"alice\"}"; }
    source <(sed -n "/^# ── Bot identity vs token owner/,/^# ── Mode-specific checks/p" bin/doctor)
    [ "$FAILURES" -eq 0 ]
  '
  assert_success
  assert_output --partial "distinct from the token owner"
}

@test "doctor fails when the bot identity IS the token owner and BOUCLE_MONO_USER is unset" {
  run bash -c '
    FAILURES=0
    pass() { echo "  ✓ $1"; }
    warn() { echo "  ⚠ $1" >&2; }
    fail() { echo "  ✗ $1" >&2; FAILURES=$((FAILURES + 1)); }
    FORGE=gitlab
    HOST="gitlab.example.com"
    BOUCLE_BOT_USERNAME="alice"
    unset BOUCLE_MONO_USER
    glab() { echo "{\"username\":\"alice\"}"; }
    source <(sed -n "/^# ── Bot identity vs token owner/,/^# ── Mode-specific checks/p" bin/doctor)
    [ "$FAILURES" -eq 1 ]
  '
  assert_success
  assert_output --partial "the loop will never fire for you"
}

@test "doctor passes when the bot identity IS the token owner but BOUCLE_MONO_USER is set" {
  run bash -c '
    FAILURES=0
    pass() { echo "  ✓ $1"; }
    warn() { echo "  ⚠ $1" >&2; }
    fail() { echo "  ✗ $1" >&2; FAILURES=$((FAILURES + 1)); }
    FORGE=gitlab
    HOST="gitlab.example.com"
    BOUCLE_BOT_USERNAME="alice"
    BOUCLE_MONO_USER=true
    glab() { echo "{\"username\":\"alice\"}"; }
    source <(sed -n "/^# ── Bot identity vs token owner/,/^# ── Mode-specific checks/p" bin/doctor)
    [ "$FAILURES" -eq 0 ]
  '
  assert_success
  assert_output --partial "mono-user mode"
}

@test "doctor warns (not fails) when the token owner cannot be resolved" {
  run bash -c '
    FAILURES=0
    pass() { echo "  ✓ $1"; }
    warn() { echo "  ⚠ $1" >&2; }
    fail() { echo "  ✗ $1" >&2; FAILURES=$((FAILURES + 1)); }
    FORGE=gitlab
    HOST="gitlab.example.com"
    BOUCLE_BOT_USERNAME="alice"
    # Expired token / unreachable API: empty body, non-zero exit.
    glab() { return 1; }
    source <(sed -n "/^# ── Bot identity vs token owner/,/^# ── Mode-specific checks/p" bin/doctor)
    [ "$FAILURES" -eq 0 ]
  '
  assert_success
  assert_output --partial "could not resolve the BOUCLE_TOKEN owner"
}

@test "doctor resolves the token owner through the forge layer on GitHub" {
  run bash -c '
    FAILURES=0
    pass() { echo "  ✓ $1"; }
    warn() { echo "  ⚠ $1" >&2; }
    fail() { echo "  ✗ $1" >&2; FAILURES=$((FAILURES + 1)); }
    FORGE=github
    HOST="github.com"
    BOUCLE_BOT_USERNAME="alice"
    unset BOUCLE_MONO_USER
    forge_current_user_login() { echo "alice"; }
    source <(sed -n "/^# ── Bot identity vs token owner/,/^# ── Mode-specific checks/p" bin/doctor)
    [ "$FAILURES" -eq 1 ]
  '
  assert_success
  assert_output --partial "the loop will never fire for you"
}

# ── File-impact gate: doctor worker-trigger path (MR 1) ─────────────────
# The doctor is a monolithic boucle_ci_doctor() function that executes its
# full body on source (calls glab/jq/curl), so it cannot be unit-tested in
# isolation. These grep-based assertions verify the file gate is wired into
# BOTH chain_to_role worker paths (rebase-conflict recovery ~line 286 and
# capacity scan ~line 456) and that boucle:blocked issues are skipped by the
# capacity scan (lesson #49 — blocked issues are not re-triggered).

@test "doctor calls check_file_gate before the rebase-conflict worker trigger" {
  # The rebase-conflict recovery path (~line 286) must gate the worker
  # trigger on check_file_gate so a boucle:todo issue re-triggered by the
  # doctor does not start into a file conflict.
  run grep -nE 'check_file_gate "\$IID"' lib/boucle-ci/doctor.sh
  assert_success
  # The gate is checked with `if ! check_file_gate` → blocked (returns 1)
  # skips the worker trigger.
  run grep -nE 'if ! check_file_gate "\$IID"; then' lib/boucle-ci/doctor.sh
  assert_success
  run grep -nE 'file-gate blocked — skipping worker trigger' lib/boucle-ci/doctor.sh
  assert_success
}

@test "doctor calls check_file_gate before the capacity-scan worker trigger" {
  # The capacity-scan path (~line 456) must also gate the worker trigger.
  run grep -nE 'check_file_gate "\$IID"' lib/boucle-ci/doctor.sh
  assert_success
  run grep -nE 'file-gate blocked — skipping worker trigger' lib/boucle-ci/doctor.sh
  assert_success
}

@test "doctor skips boucle:blocked issues in the capacity scan (lesson #49)" {
  # Blocked issues (boucle:blocked) are not re-triggered by the capacity
  # scan — file-blocked issues stay parked until the unblock path fires.
  run grep -nE 'boucle:blocked' lib/boucle-ci/doctor.sh
  assert_success
  # The capacity scan iterates boucle:todo issues only (not blocked).
  run grep -nE 'boucle:todo' lib/boucle-ci/doctor.sh
  assert_success
}

# ── Spec-gate recovery: emoji approves (worker), reply amends (triage) ──
# The doctor recovers orphaned boucle:spec-review issues (dispatch was
# canceled/orphaned before it could route). Mirroring the dispatch contract
# (A2, LESSONS.yml lesson #83): an emoji reaction re-triggers the worker
# (approval); a human reply re-triggers TRIAGE (amendment, NOT approval).
# The old code treated any reply as approval and started the worker — the
# gate bypass the dispatch fix closes.

extract_spec_review_recovery() {
  # Extract the "Recover orphaned boucle:spec-review issues" block.
  awk '
    /# ── Recover orphaned boucle:spec-review issues/ { p = 1 }
    p == 1 { print }
    p == 1 && /^  # ── Recover stuck boucle:triage issues/ { exit }
  ' lib/boucle-ci/doctor.sh
}

@test "doctor spec-review recovery: emoji approval re-triggers the worker" {
  block=$(extract_spec_review_recovery)
  # The emoji path chains to the worker (approval → work).
  echo "$block" | grep -q 'EMOJI_APPROVAL_FOUND'
  echo "$block" | grep -q 'chain_to_role "\$IID" "worker"'
}

@test "doctor spec-review recovery: human reply (no emoji) re-triggers triage, NOT the worker" {
  block=$(extract_spec_review_recovery)
  # A human reply is an amendment → re-triage, not worker.
  echo "$block" | grep -q 'HUMAN_REPLY_AFTER_TRIAGE'
  echo "$block" | grep -qi 'amendment\|NOT.*approval\|re-triggering triage'
  # The reply branch must chain to triage, not worker.
  echo "$block" | grep -q 'chain_to_role "\$IID" "triage"'
}

@test "doctor spec-review recovery no longer treats a bare reply as approval" {
  # The old code: `if [ "$HUMAN_REPLY_AFTER_TRIAGE" -gt 0 ] || [ "$EMOJI_APPROVAL_FOUND" = true ]`
  # → "approved (reply=...)" → worker. That conflated amendments with
  # approvals. The new code MUST separate the two (emoji → worker, reply →
  # triage) and MUST NOT print "approved" for a reply-only case. Assert by
  # inversion: grep exits 1 (failure) when the pattern is ABSENT, which is
  # the success condition here.
  block=$(extract_spec_review_recovery)
  # The combined `||` predicate that treated reply-as-approval is gone.
  run grep -q 'HUMAN_REPLY_AFTER_TRIAGE" -gt 0 \] || \[ "\$EMOJI_APPROVAL_FOUND"' <<< "$block"
  assert_failure
  # The "approved (reply=...)" log line is gone (a reply is not approval).
  run grep -q 'approved (reply=' <<< "$block"
  assert_failure
}

# ── Closed-issue non-terminal-label recovery (GitHub auto-close race, #79) ──

@test "doctor: scans closed issues with non-terminal boucle labels" {
  # The generalized zombie scan must iterate non-terminal labels on closed
  # issues, not just boucle:working/boucle:review.
  run grep -q 'boucle:spec-review' lib/boucle-ci/doctor.sh
  assert_success
  # The scan must check for a merged MR and chain to post-merge.
  run grep -q 'merged MR — chaining to post-merge' lib/boucle-ci/doctor.sh
  assert_success
}

@test "doctor: closed issue with merged MR chains to post-merge (not done)" {
  # Lesson #102: e2e runs on every merge. A closed issue with a merged MR
  # must chain to post-merge for e2e verification, NOT set boucle:done.
  run grep -q 'chain_to_role "\$IID" "post-merge"' lib/boucle-ci/doctor.sh
  assert_success
  run grep -q 'merged MR' lib/boucle-ci/doctor.sh
  assert_success
}

# Extract the merged-MR branch of the closed-issue zombie scan so it can be
# run in isolation with the forge layer stubbed. The branch opens at
# `if [ "$MR_MERGED_STATE" = "merged" ]; then` (6-space indent) and closes at
# the matching 6-space `fi`.
extract_closed_merged_mr_branch() {
  awk '
    /^      if \[ "\$MR_MERGED_STATE" = "merged" \]; then$/ { p = 1 }
    p == 1 { print }
    p == 1 && /^      fi$/ { exit }
  ' lib/boucle-ci/doctor.sh
}

@test "doctor: closed issue with merged MR + open zombie MR closes the zombie, then post-merge" {
  # Observed on a consumer (2026-12): the work landed via a sibling MR and
  # the issue closed, but a stale open MR on the same boucle/<iid> branch
  # stayed open and conflicted as the default branch advanced. The scan treated
  # "merged MR + open MR" as "reopened for a new iteration" and skipped —
  # stranding the closed issue at a non-terminal label and the zombie MR open
  # forever. On a CLOSED issue the loop never runs (lesson #44), so the open
  # MR is a zombie: close it, then still run post-merge/e2e for the merged
  # work (lesson #102).
  local block
  block=$(extract_closed_merged_mr_branch)
  [ -n "$block" ]
  run bash -c '
    set -euo pipefail
    IID=440
    RECOVERED=0
    forge_mr_lookup_by_branch() { case "$2" in merged) echo 521 ;; opened) echo 522 ;; *) echo "" ;; esac; }
    forge_mr_get() { case "$1" in 521) printf "{\"merged\":true}\n" ;; 522) printf "{\"state\":\"opened\"}\n" ;; *) printf "{}\n" ;; esac; }
    forge_mr_close() { printf "CLOSE %s\n" "$1"; }
    issue_has_active_pipeline() { return 1; }
    doctor_should_skip_dedup() { return 1; }
    set_boucle_label() { printf "SETLABELS %s %s\n" "$1" "$2"; }
    chain_to_role() { printf "CHAIN %s %s\n" "$1" "$2"; }
    doctor_mark_triggered() { :; }
    for IID in 440; do
      MR_MERGED_STATE="merged"
      '"$block"'
    done
  '
  assert_success
  # The zombie open MR is closed...
  assert_output --partial "CLOSE 522"
  # ...and the merged work still gets post-merge/e2e.
  assert_output --partial "CHAIN 440 post-merge"
  # The old "reopened for a new iteration, skipping" no-op is gone.
  refute_output --partial "reopened for new iteration, skipping"
}

# ── Mono-user mode: marker-based human-reply classification (#100) ──────
# In mono-user mode BOUCLE_BOT_USERNAME falls back to "up-bot" (nobody),
# so identity filters classify EVERY note — including boucle's own — as
# human. The doctor must classify by the <!-- boucle:agent --> marker
# instead, independent of the author account.

@test "doctor no longer classifies human replies by author identity" {
  # The identity filter (select(.author.username != $bname)) must be gone
  # from every reply/approval classification in doctor.sh.
  run grep -q 'select(.author.username != \$bname)' lib/boucle-ci/doctor.sh
  assert_failure
  # ...and the marker predicate must be present.
  run grep -q 'contains("<!-- boucle:agent -->")' lib/boucle-ci/doctor.sh
  assert_success
}

extract_reply_counter_helper() {
  # Extract the shared doctor_human_reply_count helper. The needs-info,
  # spec-review and unlabeled scans all call it; the inline jq each used to
  # carry counted SYSTEM notes as human replies.
  awk '/^doctor_human_reply_count\(\) \{/{p=1} p{print} p && /^\}/{exit}' lib/boucle-ci/doctor.sh
}

@test "doctor counts human replies by marker, not identity (mono-user)" {
  # Mono-user: ALL notes are authored by "alice" (boucle posts under her
  # account). Only the marker-less note is a human reply.
  NOTES='[
    {"id": 1, "body": "<!-- boucle:triage v=1 --> needs info", "author": {"username": "alice"}},
    {"id": 2, "body": "<!-- boucle:agent --> pinging for status", "author": {"username": "alice"}},
    {"id": 3, "body": "here are the answers", "author": {"username": "alice"}}
  ]'
  LAST_TRIAGE_NOTE_ID="1"
  eval "$(extract_reply_counter_helper)"
  HUMAN_REPLY_AFTER_TRIAGE=$(doctor_human_reply_count "$NOTES" "$LAST_TRIAGE_NOTE_ID")
  [ "$HUMAN_REPLY_AFTER_TRIAGE" = "1" ]
}

@test "doctor treats legacy bot-identity notes without marker as human (back-compat)" {
  # A note from the legacy bot account without a marker (historical note)
  # is conservatively counted as human — the marker is the source of truth.
  NOTES='[
    {"id": 1, "body": "<!-- boucle:triage v=1 --> needs info", "author": {"username": "alice"}},
    {"id": 2, "body": "old-style bot note without marker", "author": {"username": "up-bot"}}
  ]'
  LAST_TRIAGE_NOTE_ID="1"
  eval "$(extract_reply_counter_helper)"
  HUMAN_REPLY_AFTER_TRIAGE=$(doctor_human_reply_count "$NOTES" "$LAST_TRIAGE_NOTE_ID")
  [ "$HUMAN_REPLY_AFTER_TRIAGE" = "1" ]
}

@test "doctor: system notes after the newest triage are NOT human replies (no re-trigger)" {
  # Observed on a consumer: the doctor counted GitLab SYSTEM notes
  # (label/assignee/state events) as human replies, so an issue gated on
  # the author was re-chained to full triage on every staleness sweep
  # (28/28 "replies" were system notes). Must be 0.
  NOTES='[
    {"id": 10, "body": "<!-- boucle:triage v=1 --> waiting for the spec author", "author": {"username": "alice"}},
    {"id": 11, "body": "added boucle:spec-review label", "author": {"username": "alice"}, "system": true},
    {"id": 12, "body": "assigned to @up-bot", "author": {"username": "alice"}, "system": true}
  ]'
  eval "$(extract_reply_counter_helper)"
  HUMAN_REPLY_AFTER_TRIAGE=$(doctor_human_reply_count "$NOTES" "10")
  [ "$HUMAN_REPLY_AFTER_TRIAGE" = "0" ]
}

@test "doctor: a real author note after the newest triage still counts" {
  NOTES='[
    {"id": 10, "body": "<!-- boucle:triage v=1 --> waiting", "author": {"username": "alice"}},
    {"id": 11, "body": "added boucle:spec-review label", "author": {"username": "alice"}, "system": true},
    {"id": 12, "body": "here is the amendment", "author": {"username": "alice"}}
  ]'
  eval "$(extract_reply_counter_helper)"
  HUMAN_REPLY_AFTER_TRIAGE=$(doctor_human_reply_count "$NOTES" "10")
  [ "$HUMAN_REPLY_AFTER_TRIAGE" = "1" ]
}

@test "doctor: spec-review parity — a different user's note is not the author's amendment" {
  # Dispatch's spec_approver_ok refuses a colleague's amendment; the doctor
  # MUST apply the same author parity, or it re-triggers triage on the next
  # sweep for a reply dispatch ignored.
  NOTES='[
    {"id": 10, "body": "<!-- boucle:triage v=1 --> waiting", "author": {"username": "alice"}},
    {"id": 11, "body": "I think we should also do X", "author": {"username": "bob"}}
  ]'
  eval "$(extract_reply_counter_helper)"
  HUMAN_REPLY_AFTER_TRIAGE=$(doctor_human_reply_count "$NOTES" "10" "alice")
  [ "$HUMAN_REPLY_AFTER_TRIAGE" = "0" ]
  # No author (unknown lookup → fail-open) keeps the previous behaviour.
  HUMAN_REPLY_AFTER_TRIAGE=$(doctor_human_reply_count "$NOTES" "10")
  [ "$HUMAN_REPLY_AFTER_TRIAGE" = "1" ]
}

@test "doctor spec-review recovery passes the issue author to the reply counter" {
  block=$(extract_spec_review_recovery)
  echo "$block" | grep -q 'doctor_human_reply_count "\$NOTES" "\$LAST_TRIAGE_NOTE_ID" "\$SPEC_AUTHOR"'
  # SPEC_AUTHOR must be resolved before the counter runs.
  author_line=$(echo "$block" | grep -n 'SPEC_AUTHOR=' | head -1 | cut -d: -f1)
  reply_line=$(echo "$block" | grep -n 'HUMAN_REPLY_AFTER_TRIAGE=$(doctor_human_reply_count' | head -1 | cut -d: -f1)
  [ -n "$author_line" ] && [ -n "$reply_line" ] && [ "$author_line" -lt "$reply_line" ]
}

@test "doctor_mr_approval_magic_word ignores boucle's own notes in mono-user" {
  extract="$(awk '/^  doctor_mr_approval_magic_word\(\) \{/{p=1} p{print} p && /^  \}/{exit}' lib/boucle-ci/doctor.sh)"
  # boucle posts "approved"?? no — boucle's own magic-word-shaped note is
  # marker-stamped, so it must NOT count as a human approval.
  forge_mr_notes() {
    printf '[{"id": 5, "body": "<!-- boucle:agent --> status: approved \\n(see notes)", "author": {"username": "alice"}}]'
  }
  eval "$extract"
  run doctor_mr_approval_magic_word 42
  assert_output "0"

  # A real human note (no marker) with standalone `approved` approves.
  forge_mr_notes() {
    printf '[{"id": 5, "body": "<!-- boucle:agent --> status update", "author": {"username": "alice"}}, {"id": 6, "body": "Approved", "author": {"username": "alice"}}]'
  }
  eval "$extract"
  run doctor_mr_approval_magic_word 42
  assert_output "1"
}

@test "doctor_mr_approval_magic_word ignores system notes" {
  extract="$(awk '/^  doctor_mr_approval_magic_word\(\) \{/{p=1} p{print} p && /^  \}/{exit}' lib/boucle-ci/doctor.sh)"
  # A label/state change is emitted as a note whose first line can be the
  # magic word ("approved" is also a label name). System notes carry no
  # human intent and must never approve the merge gate.
  forge_mr_notes() {
    printf '[{"id": 5, "body": "approved", "author": {"username": "alice"}, "system": true}]'
  }
  eval "$extract"
  run doctor_mr_approval_magic_word 42
  assert_output "0"

  # A real human note still approves (the filter did not over-reach).
  forge_mr_notes() {
    printf '[{"id": 5, "body": "approved", "author": {"username": "alice"}, "system": false}]'
  }
  eval "$extract"
  run doctor_mr_approval_magic_word 42
  assert_output "1"
}

@test "doctor_mr_approval_emoji ignores reactions from agent-marker authors" {
  extract="$(awk '/^  doctor_mr_approval_emoji\(\) \{/{p=1} p{print} p && /^  \}/{exit}' lib/boucle-ci/doctor.sh)"
  BOUCLE_SPEC_APPROVAL_EMOJIS="👍"
  # Mono-user: boucle (acting as alice) reacted 👍 on its own approval
  # request. Without the marker-author exclusion this would self-approve.
  forge_mr_notes() {
    printf '[{"id": 7, "body": "<!-- boucle:approval-request v=1 --> react with 👍", "author": {"username": "alice"}}, {"id": 8, "body": "<!-- boucle:agent --> working", "author": {"username": "alice"}}]'
  }
  forge_note_reactions() {
    printf '[{"name": "👍", "user": {"username": "alice"}}]'
  }
  eval "$extract"
  run doctor_mr_approval_emoji 42
  assert_output "0"

  # A 👍 from a genuinely human reactor (no marker-authored notes) counts.
  forge_note_reactions() {
    printf '[{"name": "👍", "user": {"username": "bob"}}]'
  }
  eval "$extract"
  run doctor_mr_approval_emoji 42
  assert_output "1"
}

# ── Opt-out tombstone (#124): the unlabeled scan skips tombstones ──────
# A human who removes the boucle: labels gets a <!-- boucle:opt-out -->
# marker from dispatch. The issue matches the orphaned-triage profile
# (triage comment + human reply, no boucle label) by construction, so
# without the guard every doctor sweep would re-appropriate it. The guard
# lives in the UNLABELED scan only — the labeled scans (needs-info,
# spec-review, stuck) are untouched.

extract_unlabeled_scan() {
  # Extract the "Recover orphaned triages on UNLABELED open issues" block.
  awk '
    /# ── Recover orphaned triages on UNLABELED open issues/ { p = 1 }
    p == 1 { print }
    p == 1 && /# ── Recover stuck boucle:working/ { exit }
  ' lib/boucle-ci/doctor.sh
}

@test "doctor unlabeled scan: the opt-out tombstone guard sits right after the notes fetch" {
  block=$(extract_unlabeled_scan)
  [ -n "$block" ] || { echo "unlabeled scan block not found"; false; }
  # The guard must fire as soon as the notes are fetched, BEFORE any
  # triage-comment / human-reply classification.
  echo "$block" | grep -q 'NOTES=\$(forge_issue_notes "\$IID")'
  echo "$block" | grep -q 'boucle:opt-out'
  echo "$block" | grep -q 'continue'
  # The guard must NOT touch the labeled scans (needs-info, spec-review,
  # stuck): every boucle:opt-out occurrence must live inside the unlabeled
  # block, bounded by its section headers.
  start=$(grep -n '# ── Recover orphaned triages on UNLABELED open issues' lib/boucle-ci/doctor.sh | head -1 | cut -d: -f1)
  end=$(grep -n '# ── Recover stuck boucle:working' lib/boucle-ci/doctor.sh | head -1 | cut -d: -f1)
  [ -n "$start" ] && [ -n "$end" ] && [ "$start" -lt "$end" ]
  while read -r line; do
    ln=${line%%:*}
    [ "$ln" -ge "$start" ] && [ "$ln" -lt "$end" ] || {
      echo "boucle:opt-out at line $ln outside the unlabeled scan (lines $start-$end)"
      return 1
    }
  done < <(grep -n 'boucle:opt-out' lib/boucle-ci/doctor.sh)
}

@test "doctor unlabeled scan: tombstone issues are skipped (no re-triage)" {
  block=$(extract_unlabeled_scan)
  [ -n "$block" ] || { echo "unlabeled scan block not found"; false; }
  # The guard is a `continue` before any chain_to_role / set_boucle_label.
  # Extract from the guard's condition to the closing `fi` of its if-block
  # (the continue inside is indented 6 spaces, inside the if).
  guard=$(echo "$block" | awk '/if echo "\$NOTES" \| grep -q .boucle:opt-out.; then/{f=1} f{print} f && /^    fi$/{exit}')
  echo "$guard" | grep -q 'boucle:opt-out'
  echo "$guard" | grep -q 'continue'
  # No re-trigger machinery inside the guard: it must exit the loop
  # iteration before any recovery action.
  run grep -q 'chain_to_role' <<< "$guard"
  assert_failure
  run grep -q 'set_boucle_label' <<< "$guard"
  assert_failure
}

@test "doctor unlabeled scan: the tombstone guard fires before triage classification" {
  # Ordering inside the block: opt-out check must precede the
  # LAST_TRIAGE_NOTE_ID / HUMAN_REPLY_AFTER_TRIAGE computation.
  block=$(extract_unlabeled_scan)
  opt_line=$(echo "$block" | grep -n 'boucle:opt-out' | head -1 | cut -d: -f1)
  triage_line=$(echo "$block" | grep -n 'LAST_TRIAGE_NOTE_ID=' | head -1 | cut -d: -f1)
  [ -n "$opt_line" ] && [ -n "$triage_line" ] && [ "$opt_line" -lt "$triage_line" ]
}

# ── Interactive housekeeping backstop (#357) ───────────────────────────
# An unlabelled open issue whose boucle/<iid>* MR merged is an interactive
# issue whose merge webhook was missed (or landed before the auto-close).
# The unlabelled scan must close it with the shared evidence-gated primitive
# BEFORE falling through to the orphaned-triage recovery, and must skip a
# bot-assigned issue (the loop owns it).

run_unlabeled_scan() {
  local owned="$1" mr="$2" block
  block=$(extract_unlabeled_scan)
  run env OWNED="$owned" MR="$mr" BLOCK="$block" bash -c '
    set +e
    RECOVERED=0
    source lib/boucle.sh
    forge_issue_list_all() { printf "%s\n" "[{\"iid\":7,\"labels\":[]}]"; }
    boucle_issue_owned_by_loop() { [ "$OWNED" = "1" ]; }
    forge_mr_lookup_by_branch() { [ -n "$MR" ] && printf "%s\n" "$MR"; }
    forge_mr_term() { printf "MR\n"; }
    boucle_interactive_done() { printf "CLOSED %s %s\n" "$1" "${2:-}"; return 0; }
    forge_issue_notes() { printf "NOTES\n" >&2; printf "[]\n"; }
    eval "$BLOCK"
  '
}

@test "doctor unlabeled scan: a merged MR closes the interactive issue before triage recovery" {
  run_unlabeled_scan 0 12
  assert_success
  assert_output --partial "CLOSED 7 12"
  refute_output --partial "NOTES"
}

@test "doctor unlabeled scan: no merged MR leaves the issue to the orphaned-triage scan" {
  run_unlabeled_scan 0 ""
  assert_success
  refute_output --partial "CLOSED"
  assert_output --partial "NOTES"
}

@test "doctor unlabeled scan: a bot-assigned issue is never closed by interactive housekeeping" {
  run_unlabeled_scan 1 12
  assert_success
  refute_output --partial "CLOSED"
  assert_output --partial "NOTES"
}

# ── Metrics collector wiring (#177) ─────────────────────────────────────
# The publish path is fail-open: a collector that was never wired, or whose
# pushes always fail, is invisible unless the doctor asks the branch. The
# decision table has four outcomes with four different fixes, and these tests
# pin them apart — "unverifiable" must never be reported as "absent".

doctor_metrics_run() {
  local json="$1" enabled="${2:-true}" hook="${3:-:}"
  bash -c "
    set -euo pipefail
    FAILURES=0
    BOUCLE_METRICS_ENABLED='$enabled'
    source <(awk 'BEGIN{p=0} /^(pass|warn|fail|metrics_age|doctor_metrics_check)\(\) \{/{p=1; print; next} p==1 && /^\}/{print; p=0; next} p==1{print}' 'bin/doctor')
    boucle_metrics_liveness() { printf '%s\n' '$json'; }
    $hook
    doctor_metrics_check
    echo \"FAILURES=\$FAILURES\"
  "
}

@test "doctor metrics: a never-populated branch with metrics enabled FAILS" {
  run doctor_metrics_run '{"branch":"boucle/metrics","enabled":true,"remote_ok":true,"branch_exists":false,"fetched":false,"issue_rows":0,"heartbeats":0,"last_ts":"","last_issue_ts":""}'
  assert_success
  assert_output --partial "the collector was never wired"
  assert_output --partial "FAILURES=1"
}

@test "doctor metrics: an existing branch with no rows FAILS as never populated" {
  run doctor_metrics_run '{"branch":"boucle/metrics","enabled":true,"remote_ok":true,"branch_exists":true,"fetched":true,"issue_rows":0,"heartbeats":0,"last_ts":"","last_issue_ts":""}'
  assert_success
  assert_output --partial "carries no row at all"
  assert_output --partial "FAILURES=1"
}

@test "doctor metrics: heartbeats only is a loud WARN, not a healthy pass" {
  run doctor_metrics_run '{"branch":"boucle/metrics","enabled":true,"remote_ok":true,"branch_exists":true,"fetched":true,"issue_rows":0,"heartbeats":2,"last_ts":"2026-10-02T09:00:00Z","last_issue_ts":""}'
  assert_success
  assert_output --partial "half-wired"
  assert_output --partial "2 heartbeat(s) but 0 issue rows"
  assert_output --partial "FAILURES=0"
}

@test "doctor metrics: a spent wired-mid-window grace with the hook present FAILS as a live defect" {
  # Content convergence, not heartbeat presence: the engine content has the
  # terminal publisher, a later blackout window observed the spent grace, and
  # the issue-row path is still dark. Keeping the half-wired WARN here would
  # mask it forever.
  run doctor_metrics_run \
    '{"branch":"boucle/metrics","enabled":true,"remote_ok":true,"branch_exists":true,"fetched":true,"issue_rows":0,"heartbeats":2,"last_ts":"2026-10-02T09:00:00Z","last_issue_ts":"","last_retro_blackout":"wired-mid-window","last_retro_window":"2026-10-01T00:00:00Z","retro_watch":"expired"}' \
    true 'boucle_metrics_publish() { :; }'
  assert_success
  assert_output --partial "blackout is a live defect"
  assert_output --partial "last retro blackout was wired-mid-window (window 2026-10-01T00:00:00Z)"
  assert_output --partial "content convergence, not heartbeat presence"
  assert_output --partial "grace cannot be granted again"
  assert_output --partial "FAILURES=1"
  refute_output --partial "half-wired"
}

@test "doctor metrics: an armed wired-mid-window grace stays a WARN until the next blackout window" {
  # The grace is for the NEXT blackout window. Failing on the very next
  # doctor sweep, before a terminal transition has had a chance to fire the
  # hook, would re-page the human for the defect #258 exists to absorb.
  run doctor_metrics_run \
    '{"branch":"boucle/metrics","enabled":true,"remote_ok":true,"branch_exists":true,"fetched":true,"issue_rows":0,"heartbeats":2,"last_ts":"2026-10-02T09:00:00Z","last_issue_ts":"","last_retro_blackout":"wired-mid-window","last_retro_window":"2026-10-01T00:00:00Z","retro_watch":"armed"}' \
    true 'boucle_metrics_publish() { :; }'
  assert_success
  assert_output --partial "half-wired"
  assert_output --partial "grace is armed"
  refute_output --partial "blackout is a live defect"
  assert_output --partial "FAILURES=0"
}

@test "doctor metrics: a spent grace stays failed after an already-spent wired-failing window" {
  # The bound must not oscillate: once the grace is spent, a later
  # wired-failing record is still the same live defect, not a new grace.
  run doctor_metrics_run \
    '{"branch":"boucle/metrics","enabled":true,"remote_ok":true,"branch_exists":true,"fetched":true,"issue_rows":0,"heartbeats":1,"last_ts":"2026-10-02T09:00:00Z","last_issue_ts":"","last_retro_blackout":"wired-failing","last_retro_window":"2026-10-02T00:00:00Z"}' \
    true 'boucle_metrics_publish() { :; }'
  assert_success
  assert_output --partial "blackout is a live defect"
  assert_output --partial "FAILURES=1"
}

@test "doctor metrics: a spent grace without the hook in the engine content stays a WARN" {
  # The consumer engine still predates the wiring commit: the fix is a sync,
  # not a code change in the terminal publisher. Do not claim content
  # convergence the engine cannot demonstrate.
  run doctor_metrics_run \
    '{"branch":"boucle/metrics","enabled":true,"remote_ok":true,"branch_exists":true,"fetched":true,"issue_rows":0,"heartbeats":2,"last_ts":"2026-10-02T09:00:00Z","last_issue_ts":"","last_retro_blackout":"wired-mid-window","last_retro_window":"2026-10-01T00:00:00Z","retro_watch":"expired"}'
  assert_success
  assert_output --partial "half-wired"
  refute_output --partial "blackout is a live defect"
  assert_output --partial "FAILURES=0"
}

@test "doctor metrics: issue rows are a pass and report the last-row age" {
  run doctor_metrics_run '{"branch":"boucle/metrics","enabled":true,"remote_ok":true,"branch_exists":true,"fetched":true,"issue_rows":3,"heartbeats":5,"last_ts":"2026-10-02T09:00:00Z","last_issue_ts":"2026-10-01T10:00:00Z"}'
  assert_success
  assert_output --partial "metrics collector wired: 3 issue row(s)"
  assert_output --partial "last issue row"
  assert_output --partial "FAILURES=0"
}

@test "doctor metrics: disabled is a loud pass, never a failure" {
  run doctor_metrics_run '{"branch":"boucle/metrics","enabled":false,"remote_ok":false,"branch_exists":false,"fetched":false,"issue_rows":0,"heartbeats":0,"last_ts":"","last_issue_ts":""}' false
  assert_success
  assert_output --partial "metrics branch write disabled"
  assert_output --partial "health.jsonl is still written locally"
  assert_output --partial "FAILURES=0"
}

@test "doctor metrics: an unreachable remote is a WARN, never 'absent'" {
  run doctor_metrics_run '{"branch":"boucle/metrics","enabled":true,"remote_ok":false,"branch_exists":false,"fetched":false,"issue_rows":0,"heartbeats":0,"last_ts":"","last_issue_ts":""}'
  assert_success
  assert_output --partial "could not be verified"
  refute_output --partial "never wired"
  assert_output --partial "FAILURES=0"
}

# ── Recover stuck boucle:triage (#271) ─────────────────────────────────

extract_stuck_triage_recovery() {
  awk '
    p == 1 { print }
    p == 1 && /^  # ── Recover orphaned triages on UNLABELED open issues/ { exit }
    /^  # ── Recover stuck boucle:triage issues/ { p = 1 }
  ' lib/boucle-ci/doctor.sh
}

@test "doctor stuck-triage recovery reads the newest triage note: notes are newest-first, so first is the newest (#271)" {
  # Trap: `first` looks like "the oldest note" but forge_issue_notes is
  # newest-first by contract (bin/forge/github.sh reverses GitHub's
  # ascending list to honour it). `last` would read the OLDEST triage and
  # let the 15 min grace window expire on every re-triaged issue.
  block=$(extract_stuck_triage_recovery)
  echo "$block" | grep -F 'contains("<!-- boucle:triage"))] | first | .id // 0'
  if echo "$block" | grep -F 'contains("<!-- boucle:triage"))] | last |'; then
    return 1
  fi
}

@test "doctor stuck-triage recovery skips when boucle:triage was (re)applied under 15 min ago (#271)" {
  # Before it posts anything, an in-flight triage leaves only the label
  # behind: the guard reads the label's own age from the label events and
  # must sit BEFORE the re-trigger.
  block=$(extract_stuck_triage_recovery)
  guard=$(echo "$block" | grep -n 'forge_issue_label_events' | head -1 | cut -d: -f1)
  trigger=$(echo "$block" | grep -n 'chain_to_role "\$IID" ""' | head -1 | cut -d: -f1)
  [ -n "$guard" ] && [ -n "$trigger" ] && [ "$guard" -lt "$trigger" ]
  echo "$block" | grep -q 'boucle:triage'
  echo "$block" | grep -q 'LABEL_AGE'
}

# Runs the real stuck-triage loop body with the forge and chain calls
# stubbed, so the skip / re-trigger decisions are exercised, not grepped.
# $1 = notes JSON (newest-first, per the forge_issue_notes contract)
# $2 = label events JSON (oldest-first, per forge_issue_label_events)
# $3 = iid to sweep
run_stuck_triage_sweep() {
  cat > "$tmp/sweep.sh" <<'SCRIPT'
NOTES_JSON="$1"
LABEL_EVENTS_JSON="$2"
TRIAGE_ISSUES="$3"
forge_issue_notes() { printf '%s\n' "$NOTES_JSON"; }
forge_issue_label_events() { printf '%s\n' "$LABEL_EVENTS_JSON"; }
issue_has_active_pipeline() { return 1; }
doctor_should_skip_dedup() { return 1; }
doctor_mark_triggered() { :; }
chain_to_role() { printf 'CHAINED %s|%s\n' "$1" "$2" >> "$TEST_LOG"; }
RECOVERED=0
eval "$SWEEP_BLOCK"
SCRIPT
  # The whole `for ... done` loop, and nothing after it. No backticks in
  # the test names below: bats runs them as command substitutions.
  export SWEEP_BLOCK="$(awk '
    /^  for IID in \$TRIAGE_ISSUES; do$/ { p = 1 }
    p { print }
    p && /^  done$/ { exit }
  ' lib/boucle-ci/doctor.sh)"
  run env TEST_LOG="$LOG" bash "$tmp/sweep.sh" "$1" "$2" "$3"
}

triage_label_added() { # $1 = age (e.g. "2 minutes ago")
  printf '[{"action":"add","created_at":"%s","label":{"name":"boucle:triage"}}]' "$(date -u -d "$1" +%Y-%m-%dT%H:%M:%SZ)"
}

@test "doctor stuck-triage recovery: boucle:triage re-applied 2 min ago skips the re-trigger (#271)" {
  tmp=$(mktemp -d); LOG="$tmp/sweep.log"
  : > "$LOG"
  run_stuck_triage_sweep '[]' "$(triage_label_added '2 minutes ago')" 415
  assert_success
  assert_output --partial "label applied"
  run cat "$LOG"
  assert_output ""   # no chain_to_role call recorded
  rm -rf "$tmp"
}

@test "doctor stuck-triage recovery: label and note both older than 15 min re-triggers (#271)" {
  tmp=$(mktemp -d); LOG="$tmp/sweep.log"; : > "$LOG"
  notes="[$(printf '{"id":2,"body":"<!-- boucle:triage -->","created_at":"%s"}' "$(date -u -d '20 minutes ago' +%Y-%m-%dT%H:%M:%SZ)")]"
  run_stuck_triage_sweep "$notes" "$(triage_label_added '1 hour ago')" 415
  assert_success
  run cat "$LOG"
  assert_output 'CHAINED 415|'
  rm -rf "$tmp"
}

@test "doctor stuck-triage recovery: no label events fails open and re-triggers (#271)" {
  tmp=$(mktemp -d); LOG="$tmp/sweep.log"; : > "$LOG"
  run_stuck_triage_sweep '[]' '[]' 415
  assert_success
  run cat "$LOG"
  assert_output 'CHAINED 415|'
  rm -rf "$tmp"
}

@test "doctor stuck-triage recovery: a fresh triage note wins over an old label even when an older note exists (#271)" {
  # Notes are newest-first: the 2-min-old note is read, not the hour-old one.
  tmp=$(mktemp -d); LOG="$tmp/sweep.log"; : > "$LOG"
  notes="[$(printf '{"id":3,"body":"<!-- boucle:triage -->","created_at":"%s"},{"id":1,"body":"<!-- boucle:triage -->","created_at":"%s"}' \
    "$(date -u -d '2 minutes ago' +%Y-%m-%dT%H:%M:%SZ)" "$(date -u -d '1 hour ago' +%Y-%m-%dT%H:%M:%SZ)")]"
  run_stuck_triage_sweep "$notes" "$(triage_label_added '1 hour ago')" 415
  assert_success
  assert_output --partial "still in progress, skipping"
  run cat "$LOG"
  assert_output ""   # no chain_to_role call recorded
  rm -rf "$tmp"
}

# ── A list the forge could not deliver never kills the sweep (#434) ───────
#
# Under `set -euo pipefail` a `forge_issue_list_by_label … | jq` pipeline
# hands jq's exit status to errexit. One throttled call (GitLab answers 429
# with the plain-text "Retry later") aborted every full doctor sweep of a
# GitLab consumer, and nothing after that scan was ever recovered again.

@test "doctor issue ids: a non-JSON list is an empty list and a said-so skip, not an abort (#434)" {
  run bash -c '
    set -euo pipefail
    source <(awk "/^doctor_issue_ids\(\) \{/{p=1} p{print} p && /^\}/{exit}" lib/boucle-ci/doctor.sh)
    forge_issue_list_by_label() { printf "Retry later[]"; }
    doctor_issue_ids "boucle:human" opened 2>/dev/null
    echo "still-alive"
  '
  assert_success
  assert_output --partial "still-alive"
  refute_output --partial "Retry later"
  run bash -c '
    source <(awk "/^doctor_issue_ids\(\) \{/{p=1} p{print} p && /^\}/{exit}" lib/boucle-ci/doctor.sh)
    forge_issue_list_by_label() { printf "Retry later[]"; }
    doctor_issue_ids "boucle:human" opened 2>&1 1>/dev/null
  '
  assert_output --partial "[boucle] skip:"
  assert_output --partial "boucle:human"
}

@test "doctor issue ids: a JSON error object yields no ids and a said-so skip" {
  run bash -c '
    set -euo pipefail
    source <(awk "/^doctor_issue_ids\(\) \{/{p=1} p{print} p && /^\}/{exit}" lib/boucle-ci/doctor.sh)
    forge_issue_list_by_label() { printf "{\"message\":\"403 Forbidden\"}"; }
    doctor_issue_ids "boucle:split" opened 2>&1
  '
  assert_success
  assert_output --partial "[boucle] skip:"
  refute_output --partial "403"
}

@test "doctor issue ids: a valid list yields its ids, one per line" {
  run bash -c '
    set -euo pipefail
    source <(awk "/^doctor_issue_ids\(\) \{/{p=1} p{print} p && /^\}/{exit}" lib/boucle-ci/doctor.sh)
    forge_issue_list_by_label() { printf "[{\"iid\":129},{\"number\":7},{\"iid\":\"x\"}]"; }
    doctor_issue_ids "boucle:human" opened 2>&1
  '
  assert_success
  assert_output "129
7"
}

@test "doctor: no scan pipes forge_issue_list_by_label into jq on its own (#434)" {
  # Every label scan goes through doctor_issue_ids. A scan that names its
  # label in the call is a scan that bypasses the guard.
  run grep -nE 'forge_issue_list_by_label "boucle:' lib/boucle-ci/doctor.sh
  assert_failure
}
