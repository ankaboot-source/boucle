#!/usr/bin/env bats
# test/dispatch.bats — the anti-loop guard.
#
# This is the highest-risk surface in boucle: a regression here does not
# produce a wrong answer, it produces an infinite loop that saturates the
# runner. The guard had no test harness before #8.
#
# boucle_ci_dispatch() is a long function that talks to the forge, so these
# tests do not run it end to end. They exercise the two pure pieces the
# guard is built from — dispatch_note_body and the marker/mono-user
# predicates — plus the guard's decision table, reconstructed from the same
# conditions the function uses. The reconstruction is asserted against the
# real source in "guard shape" tests below, so it cannot silently drift.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  export BOUCLE_HOME="$PWD"
  export BOUCLE_FORGE=gitlab
  # shellcheck disable=SC1091
  source bin/forge/common.sh
  # shellcheck disable=SC1091
  source lib/boucle.sh
  # shellcheck disable=SC1091
  source lib/boucle-ci/dispatch.sh
  # shellcheck disable=SC2154 # BATS_TEST_TMPDIR is provided by bats
  PAYLOAD="$BATS_TEST_TMPDIR/payload.json"
}

# ── Syntax / formatting ───────────────────────────────────────────────

@test "lib/boucle-ci/dispatch.sh parses without syntax error" {
  run bash -n lib/boucle-ci/dispatch.sh
  assert_success
}

@test "lib/boucle-ci/dispatch.sh passes shfmt -d" {
  if ! command -v shfmt > /dev/null 2>&1; then skip "shfmt not installed"; fi
  run shfmt -d -i 2 -bn -ci -sr lib/boucle-ci/dispatch.sh
  assert_success
}

# ── dispatch_note_body: forge-agnostic comment extraction ─────────────

@test "dispatch_note_body reads a GitLab note payload" {
  echo '{"object_kind":"note","object_attributes":{"note":"human reply"}}' > "$PAYLOAD"
  BOUCLE_TRIGGER_PAYLOAD="$PAYLOAD" run dispatch_note_body
  assert_success
  assert_output "human reply"
}

@test "dispatch_note_body reads a GitHub issue_comment payload" {
  echo '{"action":"created","comment":{"body":"human reply"}}' > "$PAYLOAD"
  BOUCLE_TRIGGER_PAYLOAD="$PAYLOAD" run dispatch_note_body
  assert_success
  assert_output "human reply"
}

@test "dispatch_note_body is empty for a non-comment event" {
  echo '{"object_kind":"issue","object_attributes":{"action":"open"}}' > "$PAYLOAD"
  BOUCLE_TRIGGER_PAYLOAD="$PAYLOAD" run dispatch_note_body
  assert_success
  assert_output ""
}

@test "dispatch_note_body is empty when the payload is not a file" {
  # The GitHub workflow used to pass the JSON itself instead of a path.
  # That must degrade to "not a comment", never to a jq error.
  BOUCLE_TRIGGER_PAYLOAD='{"comment":{"body":"x"}}' run dispatch_note_body
  assert_success
  assert_output ""
}

@test "dispatch_note_body is empty when the payload is unset" {
  BOUCLE_TRIGGER_PAYLOAD="" run dispatch_note_body
  assert_success
  assert_output ""
}

@test "dispatch_note_body survives a malformed payload" {
  echo 'not json at all' > "$PAYLOAD"
  BOUCLE_TRIGGER_PAYLOAD="$PAYLOAD" run dispatch_note_body
  assert_success
  assert_output ""
}

# ── dispatch_is_github_pr_comment: PR-comment routing discriminator ────

@test "dispatch_is_github_pr_comment is true for a PR comment" {
  echo '{"issue":{"number":8,"pull_request":{}}}' > "$PAYLOAD"
  BOUCLE_TRIGGER_PAYLOAD="$PAYLOAD" run dispatch_is_github_pr_comment
  assert_success
}

@test "dispatch_is_github_pr_comment is false for a plain-issue comment" {
  echo '{"issue":{"number":2}}' > "$PAYLOAD"
  BOUCLE_TRIGGER_PAYLOAD="$PAYLOAD" run dispatch_is_github_pr_comment
  assert_failure
}

@test "dispatch_is_github_pr_comment is false when the payload is unset" {
  BOUCLE_TRIGGER_PAYLOAD="" run dispatch_is_github_pr_comment
  assert_failure
}

@test "dispatch_is_github_pr_comment is false when the payload is not a file" {
  BOUCLE_TRIGGER_PAYLOAD='{"issue":{"pull_request":{}}}' run dispatch_is_github_pr_comment
  assert_failure
}

@test "dispatch_is_github_pr_comment is false for a malformed payload" {
  echo 'not json at all' > "$PAYLOAD"
  BOUCLE_TRIGGER_PAYLOAD="$PAYLOAD" run dispatch_is_github_pr_comment
  assert_failure
}

# ── Marker round-trip: what forge_issue_note writes, dispatch detects ──

@test "a comment stamped by the forge layer is detected as boucle's own" {
  body="$(stamp_agent_marker 'triage analysis')"
  run has_agent_marker "$body"
  assert_success
}

@test "a plain human comment is not detected as boucle's own" {
  run has_agent_marker "looks good to me, ship it"
  assert_failure
}

@test "a human quoting boucle's rendered comment is still not boucle" {
  # The marker is an HTML comment: it does not survive a copy-paste of the
  # rendered text, only of the raw source. Quoting the visible body must
  # not make a human reply look like a bot write.
  run has_agent_marker "you said: triage analysis — I disagree"
  assert_failure
}

# ── mono-user predicate ───────────────────────────────────────────────

@test "boucle_mono_user is false when BOUCLE_MONO_USER is unset" {
  unset BOUCLE_MONO_USER
  run boucle_mono_user
  assert_failure
}

@test "boucle_mono_user is false when BOUCLE_MONO_USER=false" {
  BOUCLE_MONO_USER=false run boucle_mono_user
  assert_failure
}

@test "boucle_mono_user is true when BOUCLE_MONO_USER=true" {
  BOUCLE_MONO_USER=true run boucle_mono_user
  assert_success
}

# ── Guard decision table ──────────────────────────────────────────────
# Reconstructs the guard from dispatch.sh's own conditions. `skipped` is
# the observable outcome: 1 means the event is discarded before routing.

guard_decision() {
  local actor="$1" mr_action="$2" note_body="$3"
  local skipped=0
  if [ -n "$note_body" ] && has_agent_marker "$note_body"; then
    skipped=1
  elif ! boucle_mono_user; then
    if [ "$actor" = "${BOUCLE_BOT_USERNAME:-}" ] && [ "$mr_action" != "merge" ]; then
      skipped=1
    fi
  fi
  echo "$skipped"
}

@test "bot mode: a bot-authored event is discarded" {
  unset BOUCLE_MONO_USER
  BOUCLE_BOT_USERNAME=up-bot run guard_decision "up-bot" "update" ""
  assert_output "1"
}

@test "bot mode: a human-authored event routes" {
  unset BOUCLE_MONO_USER
  run guard_decision "alice" "update" ""
  assert_output "0"
}

@test "bot mode: the MR merge webhook survives the bot filter" {
  # The merger runs as the bot, so its merge webhook is bot-authored and
  # would be discarded like any other. Without this exception the catchup
  # never runs and the issue stays at boucle:merging forever.
  unset BOUCLE_MONO_USER
  BOUCLE_BOT_USERNAME=up-bot run guard_decision "up-bot" "merge" ""
  assert_output "0"
}

@test "mono-user: the human's own action routes (this is the whole point)" {
  # With the actor guard still in force this returned 1, and the loop
  # never fired for the account that owned the token.
  BOUCLE_MONO_USER=true BOUCLE_BOT_USERNAME=alice run guard_decision "alice" "update" ""
  assert_output "0"
}

@test "mono-user: the human's own comment routes" {
  BOUCLE_MONO_USER=true BOUCLE_BOT_USERNAME=alice \
    run guard_decision "alice" "" "please add a dark mode"
  assert_output "0"
}

@test "mono-user: boucle's own comment is discarded by the marker" {
  body="$(stamp_agent_marker 'reviewer verdict: FAIL')"
  BOUCLE_MONO_USER=true BOUCLE_BOT_USERNAME=alice \
    run guard_decision "alice" "" "$body"
  assert_output "1"
}

@test "bot mode: boucle's own comment is discarded by the marker too" {
  # Defense-in-depth: the marker must fire even when the actor guard would
  # have caught it anyway, because webhook reordering can defeat the actor
  # path (the note lands on the new state after the label change).
  unset BOUCLE_MONO_USER
  body="$(stamp_agent_marker 'triage: spec ready for review')"
  run guard_decision "alice" "" "$body"
  assert_output "1"
}

@test "mono-user: a marked comment on a paused state is still discarded" {
  # The spec-review race: triage posts the spec, the label webhook
  # overtakes it, and the comment lands on boucle:spec-review. Routing it
  # would start the worker BEFORE the human approved.
  body="$(stamp_agent_marker 'Spec\n\n## Acceptance criteria')"
  BOUCLE_MONO_USER=true BOUCLE_BOT_USERNAME=alice \
    run guard_decision "alice" "" "$body"
  assert_output "1"
}

# ── Guard shape: the reconstruction above must match the real source ───
# These pin the conditions so guard_decision cannot drift from dispatch.sh
# without a test failing.

@test "dispatch gates the actor check on mono-user" {
  run grep -A2 'if ! boucle_mono_user; then' lib/boucle-ci/dispatch.sh
  assert_success
  assert_output --partial 'BOUCLE_BOT_USERNAME'
}

@test "dispatch checks the agent marker before the actor check" {
  marker_line=$(grep -n 'has_agent_marker "\$NOTE_BODY"' lib/boucle-ci/dispatch.sh | head -1 | cut -d: -f1)
  actor_line=$(grep -n 'if ! boucle_mono_user; then' lib/boucle-ci/dispatch.sh | head -1 | cut -d: -f1)
  [ -n "$marker_line" ]
  [ -n "$actor_line" ]
  [ "$marker_line" -lt "$actor_line" ]
}

@test "dispatch preserves the MR merge exception" {
  run grep -q 'MR_ACTION" != "merge"' lib/boucle-ci/dispatch.sh
  assert_success
}

# ── dispatch_human_actor: mono-user-aware human detection ─────────────
# The per-block actor checks (spec-review, needs-info, human routing)
# must not use a bare ACTOR != BOT_USERNAME test — in mono-user mode
# the human IS the bot account, so that test discards every human
# approval/reply and strands the issue at spec-review / needs-info /
# human forever (issue #35). The marker check at the top already
# filters boucle's own notes; dispatch_human_actor defers to it in
# mono-user mode.

@test "dispatch_human_actor is defined" {
  run grep -q '^dispatch_human_actor()' lib/boucle-ci/dispatch.sh
  assert_success
}

@test "dispatch_human_actor: mono-user human routes (the #35 bug)" {
  BOUCLE_MONO_USER=true BOUCLE_BOT_USERNAME=alice \
    run dispatch_human_actor "alice"
  assert_success
}

@test "dispatch_human_actor: bot mode bot actor is filtered" {
  unset BOUCLE_MONO_USER
  BOUCLE_BOT_USERNAME=boucle-bot run dispatch_human_actor "boucle-bot"
  assert_failure
}

@test "dispatch_human_actor: bot mode human actor routes" {
  unset BOUCLE_MONO_USER
  BOUCLE_BOT_USERNAME=boucle-bot run dispatch_human_actor "alice"
  assert_success
}

@test "dispatch_human_actor: mono-user with empty BOUCLE_BOT_USERNAME routes" {
  # No consumer-specific default — if unset, it's unset.
  BOUCLE_MONO_USER=true BOUCLE_BOT_USERNAME="" \
    run dispatch_human_actor "alice"
  assert_success
}

@test "spec-review / needs-info / human routing use dispatch_human_actor" {
  # A bare [ "$ACTOR" != ... ] on these paths is the bug that stranded #35.
  # At least 3 call sites (needs-info, spec-review, human).
  count=$(grep -c 'dispatch_human_actor' lib/boucle-ci/dispatch.sh)
  [ "$count" -ge 3 ]
}

@test "needs-info: a thumbs_down reaction re-triggers triage (#186)" {
  # The first-issue profile determination asks a yes/no question and 👎
  # ("stay site") is a decisive answer — the needs-info emoji branch must
  # accept thumbs_down, not only the spec-approval set.
  block=$(awk '
    /^  elif echo "\$LABELS" \| grep -q "boucle:needs-info"; then$/ { p = 1 }
    p == 1 { print }
    p == 1 && /^  elif echo "\$LABELS" \| grep -q "boucle:todo"/ { exit }
  ' lib/boucle-ci/dispatch.sh)
  echo "$block" | grep -q 'thumbs_down'
  echo "$block" | grep -q 'SHOULD_TRIAGE=true'
}

# ── Spec-gate approval contract (A2, lesson #83 + #89): three approval signals ─
# A human reply on a boucle:spec-review issue is an amendment UNLESS its first
# line is the magic word `approved` (case-insensitive, standalone). The magic
# word, the `boucle:approved` label, and an emoji reaction all approve the
# spec and trigger the worker. Any other reply re-triggers triage. See
# LESSONS.yml #83, #89.

extract_spec_review_block() {
  awk '
    /^  elif echo "\$LABELS" \| grep -q "boucle:spec-review"; then$/ { p = 1 }
    p == 1 { print }
    p == 1 && /^  elif echo "\$LABELS" \| grep -q "boucle:human"/ { exit }
    p == 1 && /^  else$/ { exit }
  ' lib/boucle-ci/dispatch.sh
}

@test "spec-review: a human EMOJI reaction approves and triggers the worker" {
  block=$(extract_spec_review_block)
  emoji_branch=$(echo "$block" | awk '/OBJECT_KIND" = "emoji"/{f=1} f&&/^[[:space:]]+fi$/{print; f=0} f')
  echo "$emoji_branch" | grep -q 'SHOULD_WORK=true'
}

@test "spec-review: the boucle:approved LABEL approves and triggers the worker" {
  block=$(extract_spec_review_block)
  label_branch=$(echo "$block" | awk '/OBJECT_KIND" = "issue" .* "labeled"/{f=1} f&&/^[[:space:]]+fi$/{print; f=0} f')
  echo "$label_branch" | grep -q 'boucle:approved'
  echo "$label_branch" | grep -q 'SHOULD_WORK=true'
}

@test "spec-review: the magic word Approved (case-insensitive) approves" {
  block=$(extract_spec_review_block)
  note_branch=$(echo "$block" | awk '/OBJECT_KIND" = "note"/{f=1} f&&/^[[:space:]]+fi$/{print; f=0} f')
  echo "$note_branch" | grep -q "tr .\[:upper:\]."
  echo "$note_branch" | grep -q "grep -qx"
  echo "$note_branch" | grep -q 'approved'
  echo "$note_branch" | grep -q 'SHOULD_WORK=true'
  echo "$note_branch" | grep -q 'SHOULD_TRIAGE=true'
}

@test "spec-review: a non-magic-word reply re-triggers triage (amendment)" {
  block=$(extract_spec_review_block)
  note_branch=$(echo "$block" | awk '/OBJECT_KIND" = "note"/{f=1} f&&/^[[:space:]]+fi$/{print; f=0} f')
  echo "$note_branch" | grep -q 'SHOULD_TRIAGE=true'
}

# ── Merge-gate approval contract (lesson #85 + #89): magic word on PR ──────
# A human comment on a PR whose issue is at boucle:approval is feedback
# (re-trigger worker) UNLESS its first line is the magic word `approved`
# (case-insensitive, standalone) — then it triggers the MERGER, not the
# worker. This mirrors the spec gate and rides on issue_comment: created
# (GitHub, where reaction webhooks do not fire). See LESSONS.yml #85, #89.

@test "merge-gate: PR comment 'approved' at boucle:approval triggers the merger" {
  # The MR-note dispatch path must check for boucle:approval + magic word
  # BEFORE the worker-feedback path. Extract the MR-note block and verify
  # it routes to the merger when the magic word is detected.
  block=$(awk '
    /MR_NOTE_IID.*OBJECT_KIND.*note/ { p = 1 }
    p == 1 { print }
    p == 1 && /^    IID=/ { exit }
  ' lib/boucle-ci/dispatch.sh)
  echo "$block" | grep -q 'boucle:approval'
  echo "$block" | grep -q 'approved'
  echo "$block" | grep -q 'forge_trigger_role.*merger'
}

@test "merge-gate: PR comment 'approved' transitions to boucle:merging" {
  block=$(awk '
    /MR_NOTE_IID.*OBJECT_KIND.*note/ { p = 1 }
    p == 1 { print }
    p == 1 && /^    IID=/ { exit }
  ' lib/boucle-ci/dispatch.sh)
  echo "$block" | grep -q 'boucle:merging'
}

@test "spec-review block documents the amendment-vs-approval contract" {
  block=$(extract_spec_review_block)
  echo "$block" | grep -qi 'amendment\|NOT an approval\|not.*approval'
}

@test "triage validation message lists all approval signals (forge-aware)" {
  # GitHub: magic word `approved` is the primary (reactions have no webhook).
  # GitLab: emoji reaction is the primary (emoji webhooks fire reliably).
  # Both: the `boucle:approved` label. The message is forge-aware — the
  # GitHub branch leads with "Reply with approved", the GitLab branch leads
  # with "React with". Both branches mention the label and the amendment path.
  run grep -E "React with .* to approve" lib/boucle-ci/triage.sh
  assert_success
  run grep -E "Reply with .approved." lib/boucle-ci/triage.sh
  assert_success
  run grep -E "to approve the spec" lib/boucle-ci/triage.sh
  assert_success
  run grep -E "boucle:approved.*label.*to approve" lib/boucle-ci/triage.sh
  assert_success
  run grep -Ei "reply.*amend|re-?trigger.*triage|A reply never approves|triage will re-run|never approves" lib/boucle-ci/triage.sh
  assert_success
}

@test "dispatch.sh has no up-bot default (consumer-specific name)" {
  run grep -n 'up-bot' lib/boucle-ci/dispatch.sh
  assert_failure
}

# ── Marker plumbing: every posting path stamps ────────────────────────

@test "every note-posting forge function stamps the agent marker" {
  for backend in bin/forge/gitlab.sh bin/forge/github.sh; do
    for fn in forge_issue_note forge_issue_note_update forge_mr_note forge_mr_note_update; do
      body=$(sed -n "/^$fn() {/,/^}/p" "$backend")
      echo "$body" | grep -q 'stamp_agent_marker' \
        || {
          echo "$backend: $fn does not stamp the agent marker"
          return 1
        }
    done
  done
}

@test "the GitHub workflow no longer subscribes to comment edits" {
  # boucle rewrites its own comments (triage, collapse-duplicate-notes),
  # and each edit used to fire a dispatch run with nothing to do.
  run grep -A1 'issue_comment:' .github/workflows/boucle.yml
  assert_success
  refute_output --partial 'edited'
}

@test "the GitHub workflow passes a payload PATH, not the payload itself" {
  # toJSON(github.event) made jq treat the whole JSON as a filename and
  # abort dispatch on every GitHub webhook.
  run grep 'BOUCLE_TRIGGER_PAYLOAD:' .github/workflows/boucle.yml
  assert_success
  assert_output --partial 'github.event_path'
  refute_output --partial 'toJSON'
}

@test "the GitHub workflow runs comment dispatches in their own concurrency lane" {
  # Amend-in-flight (issue #2, a consumer): a human comment during a
  # worker run fires an issue_comment dispatch that must re-trigger the
  # worker. GitHub Actions de-duplicates QUEUED runs inside one
  # concurrency group even with cancel-in-progress: false — so if the
  # comment dispatch shares a group with the issues:labeled webhook of
  # the worker's OWN terminal transition, the still-queued comment
  # dispatch is cancelled and the amendment never reaches a worker.
  run grep 'boucle-dispatch-note-' .github/workflows/boucle.yml
  assert_success
  # The note lane is keyed on the comment events...
  assert_output --partial "github.event_name == 'issue_comment'"
  assert_output --partial "github.event_name == 'pull_request_review_comment'"
  # ...and sits on the same workflow-level group line as the other two
  # lanes (workflow_dispatch → boucle-issue-, other webhooks →
  # boucle-dispatch-), i.e. it is a third branch, not a rename.
  assert_output --partial "github.event_name == 'workflow_dispatch'"
  assert_output --partial 'boucle-issue-{0}'
  assert_output --partial 'boucle-dispatch-{0}'
}

@test "the GitHub workflow: the note lane is checked BEFORE the generic dispatch lane" {
  # GitHub expressions short-circuit: if the generic boucle-dispatch-{0}
  # branch came first, issue_comment events would never reach the note
  # lane and the race would return.
  run awk '
    /boucle-dispatch-note-\{0\}/ {
      note = index($0, "boucle-dispatch-note-{0}")
      # \047 = single quote: match the generic lane as a quoted format
      # argument so it cannot match inside boucle-dispatch-note-{0}.
      generic = index($0, "\047boucle-dispatch-{0}\047")
      ok = (note > 0 && generic > note)
      found = 1
    }
    END { exit !(found && ok) }
  ' .github/workflows/boucle.yml
  assert_success
}


# ── Escalation note contract (lesson #59) ────────────────────────────────
# A terminal transition (boucle:human / boucle:done) without its explanation
# note is a silent failure: the human sees a state, no message. The note
# helpers MUST fail loud (real exit code, stderr WARN) and every escalation
# site MUST post the note BEFORE the label and abort if the POST fails.

@test "forge_issue_note returns the real POST exit code, not 0" {
  # Contract (bin/forge/common.sh): "Returns 0 on success." The GitLab
  # helper used to swallow failures with `|| true` — the label flipped to
  # boucle:human while the explanation note was silently dropped (observed
  # on a consumer work item, 2026-08). gitlab.sh must propagate the rc.
  run sed -n "/^forge_issue_note() {/,/^}/p" bin/forge/gitlab.sh
  assert_success
  assert_output --partial 'rc=$?'
  refute_output --partial '|| true'
  # Same for the MR variant.
  run sed -n "/^forge_mr_note() {/,/^}/p" bin/forge/gitlab.sh
  assert_success
  refute_output --partial '|| true'
  # GitHub backend: the silent wrapper must no longer swallow failures.
  run sed -n "/^_gh_api_silent() {/,/^}/p" bin/forge/github.sh
  assert_success
  assert_output --partial 'rc=$?'
  refute_output --partial '|| true'
}

@test "escalation sites post the note BEFORE the terminal label, in both copies" {
  # Worker + reviewer + merger + e2e + catchup + triage + dispatch.
  # Pattern: `if ! forge_issue_note ...; then FAIL; exit 1; fi`
  # BEFORE `set_boucle_label ... boucle:human`. A label-then-swallowed-note
  # ordering is the exact bug from lesson #59.
  local files=(
    lib/boucle-ci/worker.sh
    lib/boucle-ci/reviewer.sh
    lib/boucle-ci/merger.sh
    lib/boucle-ci/e2e.sh
    lib/boucle-ci/catchup.sh
    lib/boucle-ci/dispatch.sh
    lib/boucle-ci/triage.sh
    lib/boucle.sh
  )
  local f line
  for f in "${files[@]}"; do
    # Every set_boucle_label ... boucle:human must be preceded (within the
    # same block) by a checked forge_issue_note. Extract each label site and
    # look backwards for `if ! forge_issue_note` before it.
    while read -r line; do
      ln=${line%%:*}
      # Look at the 12 lines before the label write for a checked note.
      prev=$(sed -n "$((ln - 12)),$((ln - 1))p" "$f")
      if ! echo "$prev" | grep -q 'if ! forge_issue_note'; then
        # Legitimate exceptions: labels already terminal-skip elsewhere, or
        # the label is part of the doc-comment list. Allow explicit markers.
        if echo "$prev" | grep -q 'retry instead of muting'; then
          continue
        fi
        echo "$f:$ln: set_boucle_label boucle:human WITHOUT a checked forge_issue_note in the preceding 12 lines"
        return 1
      fi
    done < <(grep -n '"boucle:human" "boucle::status::human"' "$f")
  done
  # The inline .gitlab-ci.yml copy must follow the same ordering.
  while read -r line; do
    ln=${line%%:*}
    prev=$(sed -n "$((ln - 12)),$((ln - 1))p" .gitlab-ci.yml)
    if ! echo "$prev" | grep -q 'if ! forge_issue_note'; then
      echo ".gitlab-ci.yml:$ln: set_boucle_label boucle:human WITHOUT a checked forge_issue_note in the preceding 12 lines"
      return 1
    fi
  done < <(grep -n '"boucle:human" "boucle::status::human"' .gitlab-ci.yml)
}

# ── check_sibling_gate: a priori serialization between siblings ───────
# Two sub-issues of the SAME parent run serially (one active at a time).
# This prevents the most frequent class of merge conflicts: siblings of
# the same domain diverging on the same components (consumer 2026-08:
# #69/#71 diverged on RightToResistBlock.astro, merger escalated).
#
# check_sibling_gate is defined in lib/boucle-ci/gates.sh (converged from
# the inline/nested def in dispatch.sh — the 2026-08 gate refactor). Extract
# it with an awk brace-counter (mirrors extract_func_body in jc.bats).

extract_sibling_gate() {
  awk '
    BEGIN { p = 0; depth = 0 }
    /^check_sibling_gate\(\) \{/ { p = 1; depth = 1; print; next }
    p == 1 {
      n = gsub(/\{/, "{"); depth += n
      n = gsub(/\}/, "}"); depth -= n
      print
      if (depth == 0) { p = 0 }
    }
  ' lib/boucle-ci/gates.sh
}

@test "check_sibling_gate blocks when a sibling is active" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    # Mock: this issue (#71) has parent #61 with an active child #69 (opened, working)
    forge_issue_get() { echo "{\"description\":\"## Parent issue\\n#61\",\"labels\":[\"boucle:todo\"]}"; }
    get_work_item_children() { echo "[{\"iid\":69,\"state\":\"opened\"}]"; }
    forge_issue_labels_get() { echo "boucle:working,boucle::status::bot"; }
    set_boucle_label() { echo "label:$*"; }
    forge_issue_note() { echo "note:$1"; }
    '"$(extract_sibling_gate)"'
    check_sibling_gate 71
  '
  # return 1 = blocked (caller must NOT trigger the worker) — expected failure.
  assert_failure
  assert_output --partial "boucle:blocked"
  assert_output --partial "sibling #69 is active"
}

@test "check_sibling_gate passes when no sibling is active" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { echo "{\"description\":\"## Parent issue\\n#61\",\"labels\":[\"boucle:todo\"]}"; }
    get_work_item_children() { echo "[]"; }
    forge_issue_labels_get() { echo ""; }
    set_boucle_label() { echo "label:$*"; }
    forge_issue_note() { echo "note:$1"; }
    '"$(extract_sibling_gate)"'
    check_sibling_gate 71
  '
  assert_success
  assert_output ""
}

@test "check_sibling_gate passes for a non-sub-issue (no parent)" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { echo "{\"description\":\"Standalone issue\",\"labels\":[\"boucle:todo\"]}"; }
    get_work_item_children() { echo "[]"; }
    '"$(extract_sibling_gate)"'
    check_sibling_gate 42
  '
  assert_success
  assert_output ""
}

# ── check_allow_list_gate: allow-list safety net ───────────────────────
# Only issues whose resolved human reporter is in BOUCLE_ALLOWED_USERS are
# accepted. Fail-open when the variable is unset. On rejection an
# explanatory note is posted and the gate returns 1 (caller must NOT
# trigger any role).

@test "check_allow_list_gate fails open when BOUCLE_ALLOWED_USERS is unset" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    unset BOUCLE_ALLOWED_USERS
    resolve_reporter_username() { echo "alice"; }
    forge_issue_note() { echo "note:$1|$2"; }
    source lib/boucle.sh
    source lib/boucle-ci/dispatch.sh
    check_allow_list_gate 42
  '
  assert_success
  refute_output --partial "note:"
}

@test "check_allow_list_gate fails open when BOUCLE_ALLOWED_USERS is empty" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    BOUCLE_ALLOWED_USERS=""
    resolve_reporter_username() { echo "alice"; }
    forge_issue_note() { echo "note:$1|$2"; }
    source lib/boucle.sh
    source lib/boucle-ci/dispatch.sh
    check_allow_list_gate 42
  '
  assert_success
  refute_output --partial "note:"
}

@test "check_allow_list_gate allows a listed author" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    BOUCLE_ALLOWED_USERS="alice,bob"
    forge_issue_note() { echo "note:$1|$2"; }
    source lib/boucle.sh
    source lib/boucle-ci/dispatch.sh
    resolve_reporter_username() { echo "alice"; }
    check_allow_list_gate 42
  '
  assert_success
  assert_output --partial "is allowed"
  refute_output --partial "note:"
}

@test "check_allow_list_gate rejects an unlisted author and posts the note" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    BOUCLE_ALLOWED_USERS="alice,bob"
    forge_issue_note() { echo "note:$1|$2"; }
    source lib/boucle.sh
    source lib/boucle-ci/dispatch.sh
    resolve_reporter_username() { echo "mallory"; }
    check_allow_list_gate 42
  '
  assert_failure
  assert_output --partial "NOT in BOUCLE_ALLOWED_USERS"
  assert_output --partial "note:42|"
  assert_output --partial "boucle:allow-list"
}

@test "check_allow_list_gate matches case-insensitively" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    BOUCLE_ALLOWED_USERS="Alice,Bob"
    forge_issue_note() { echo "note:$1|$2"; }
    source lib/boucle.sh
    source lib/boucle-ci/dispatch.sh
    resolve_reporter_username() { echo "alice"; }
    check_allow_list_gate 42
  '
  assert_success
  assert_output --partial "is allowed"
  refute_output --partial "note:"
}

@test "check_allow_list_gate trims whitespace around usernames" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    BOUCLE_ALLOWED_USERS=" alice , bob "
    forge_issue_note() { echo "note:$1|$2"; }
    source lib/boucle.sh
    source lib/boucle-ci/dispatch.sh
    resolve_reporter_username() { echo "bob"; }
    check_allow_list_gate 42
  '
  assert_success
  assert_output --partial "is allowed"
  refute_output --partial "note:"
}

@test "check_allow_list_gate fails open when the reporter cannot be resolved" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    BOUCLE_ALLOWED_USERS="alice,bob"
    forge_issue_note() { echo "note:$1|$2"; }
    source lib/boucle.sh
    source lib/boucle-ci/dispatch.sh
    resolve_reporter_username() { echo ""; }
    check_allow_list_gate 42
  '
  assert_success
  assert_output --partial "failing OPEN"
  refute_output --partial "note:"
}

@test "lib defines check_allow_list_gate" {
  # The gate lives in lib/boucle.sh (not lib/boucle-ci/dispatch.sh) so it
  # is available to BOTH the extracted lib path (bin/boucle-ci) AND the
  # inline .gitlab-ci.yml jobs (which source only lib/boucle.sh).
  run grep -E '^check_allow_list_gate\(\)' lib/boucle.sh
  assert_success
}

# ── GitHub → GitLab MR action vocabulary ──────────────────────────────
# The router's case arms speak GitLab (open/update/close/reopen/approved/
# unapproved/merge). GitHub sends its own words, and passing them through
# untranslated matched no arm — every PR webhook fell through to skip.

gh_payload() {
  echo "$1" > "$PAYLOAD"
  export BOUCLE_TRIGGER_PAYLOAD="$PAYLOAD"
}

@test "github: synchronize maps to the GitLab update action" {
  # The event behind "push to boucle/<iid> → re-review" (SKILL.md §4.4).
  gh_payload '{"action":"synchronize","pull_request":{"number":7}}'
  run dispatch_github_mr_action pull_request
  assert_output "update"
}

@test "github: a merged PR maps to merge, not close" {
  # GitHub reports a merge as a close; only .pull_request.merged separates
  # them, and the difference decides catchup vs worker re-run.
  gh_payload '{"action":"closed","pull_request":{"number":7,"merged":true}}'
  run dispatch_github_mr_action pull_request
  assert_output "merge"
}

@test "github: a closed-unmerged PR maps to close" {
  gh_payload '{"action":"closed","pull_request":{"number":7,"merged":false}}'
  run dispatch_github_mr_action pull_request
  assert_output "close"
}

@test "github: opened and reopened map to the GitLab words" {
  gh_payload '{"action":"opened","pull_request":{"number":7}}'
  run dispatch_github_mr_action pull_request
  assert_output "open"
  gh_payload '{"action":"reopened","pull_request":{"number":7}}'
  run dispatch_github_mr_action pull_request
  assert_output "reopen"
}

@test "github: an approving review maps to approved" {
  gh_payload '{"action":"submitted","review":{"state":"approved"}}'
  run dispatch_github_mr_action pull_request_review
  assert_output "approved"
}

@test "github: a dismissed review maps to unapproved" {
  gh_payload '{"action":"dismissed","review":{"state":"dismissed"}}'
  run dispatch_github_mr_action pull_request_review
  assert_output "unapproved"
}

@test "github: a non-approving review stays on the note path" {
  # Review feedback must keep re-triggering the worker, so these map to
  # empty and the caller leaves OBJECT_KIND=note.
  gh_payload '{"action":"submitted","review":{"state":"changes_requested"}}'
  run dispatch_github_mr_action pull_request_review
  assert_output ""
  gh_payload '{"action":"submitted","review":{"state":"commented"}}'
  run dispatch_github_mr_action pull_request_review
  assert_output ""
}

@test "github: actions with no arm map to empty" {
  for act in ready_for_review review_requested edited; do
    gh_payload "{\"action\":\"$act\",\"pull_request\":{\"number\":7}}"
    run dispatch_github_mr_action pull_request
    assert_output ""
  done
}

@test "github: a GitLab payload is untouched by the translator" {
  # The translator only speaks for GitHub events; a GitLab MR webhook must
  # not be rewritten by it.
  gh_payload '{"object_kind":"merge_request","object_attributes":{"action":"merge"}}'
  run dispatch_github_mr_action merge_request
  assert_output ""
}

@test "dispatch_github_mr_action is silent on a missing payload" {
  BOUCLE_TRIGGER_PAYLOAD="$BATS_TEST_TMPDIR/nope.json" run dispatch_github_mr_action pull_request
  assert_success
  assert_output ""
}

# ── MR payload shape: both forges ─────────────────────────────────────

@test "the MR handler reads the branch and IID from both forge shapes" {
  # Reading only .object_attributes left every GitHub PR webhook with an
  # empty source branch, so it exited as "not a boucle branch".
  run grep -q 'object_attributes.source_branch // .pull_request.head.ref' lib/boucle-ci/dispatch.sh
  assert_success
  run grep -q 'object_attributes.iid // .pull_request.number' lib/boucle-ci/dispatch.sh
  assert_success
}

@test "the GitHub workflow subscribes to PR synchronize" {
  # Without it, pushes to a PR run no CI: the check stays pinned to the SHA
  # the PR opened with.
  run grep -qE '^\s+types:.*synchronize' .github/workflows/boucle.yml
  assert_success
}

# ── Amend-in-flight (issue #2): human comment on boucle:working ──────────
# A human comment on an issue at boucle:working is a mid-implementation
# course correction. The dispatch must re-trigger the worker (secondary
# worker with the comment injected via BOUCLE_ISSUE_NOTES), not no-op.
# The worker's terminal transition to boucle:review is guarded against
# clobbering the boucle:todo this branch sets — see the terminal-transition
# guard tests below.

extract_working_amend_block() {
  awk '
    /^  elif echo "\$LABELS" \| grep -q "boucle:working"; then$/ { p = 1 }
    p == 1 { print }
    p == 1 && /^  elif \[ "\$ACTION" = "open" \] \|\| \[ "\$ACTION" = "opened" \]; then$/ { exit }
  ' lib/boucle-ci/dispatch.sh
}

@test "amend-in-flight: a human note on boucle:working sets SHOULD_WORK=true" {
  block=$(extract_working_amend_block)
  [ -n "$block" ] || { echo "boucle:working amend block not found"; false; }
  echo "$block" | grep -q 'OBJECT_KIND" = "note"'
  echo "$block" | grep -q 'dispatch_human_actor'
  echo "$block" | grep -q 'SHOULD_WORK=true'
}

@test "amend-in-flight: the branch is gated on dispatch_human_actor (mono-user-safe)" {
  block=$(extract_working_amend_block)
  # The human-actor guard must wrap the note path, same as boucle:human.
  echo "$block" | grep -q 'dispatch_human_actor'
  # Non-note events (emoji, issue updates) must NOT trigger the amend —
  # the note path is gated on OBJECT_KIND == "note" AND dispatch_human_actor.
  echo "$block" | grep -q 'OBJECT_KIND" = "note"'
  echo "$block" | grep -q 'dispatch_human_actor; then'
}

@test "amend-in-flight: the branch sits between boucle:human and the open-issue fallthrough" {
  # Ordering matters: boucle:working must be checked AFTER boucle:human
  # (an issue flipped to human by the worker's own escalation takes
  # precedence) and BEFORE the open-event fallthrough (#124: unlabeled
  # routes only on an explicit open/opened action).
  run awk '
    /elif echo "\$LABELS" \| grep -q "boucle:human"; then/ { human = NR }
    /elif echo "\$LABELS" \| grep -q "boucle:working"; then/ { working = NR }
    /elif \[ "\$ACTION" = "open" \] \|\| \[ "\$ACTION" = "opened" \]; then/ { open = NR }
    END { exit !(human > 0 && working > human && open > working) }
  ' lib/boucle-ci/dispatch.sh
  assert_success
}

@test "amend-in-flight: the block documents the secondary-worker pattern + concurrency" {
  block=$(extract_working_amend_block)
  # The comment must explain the reuse of the MR-note secondary-worker pattern.
  echo "$block" | grep -qi 'secondary.worker\|secondary-worker'
  # The comment must reference resource_group serialization.
  echo "$block" | grep -qi 'resource_group'
  # The comment must reference the terminal-transition guard in worker.sh.
  echo "$block" | grep -qi 'terminal.transition\|terminal-transition guard'
}

# ── Worker terminal-transition guard (issue #2): don't clobber a queued amend ─
# If a human commented during the worker run, dispatch set boucle:todo to
# queue an amend-worker. The in-flight worker's terminal set_boucle_label
# boucle:review would clobber that boucle:todo. The guard detects the amend
# and skips the review transition + reviewer chain.

@test "worker: terminal-transition guard checks for boucle:todo before setting boucle:review" {
  # The guard must read the current labels and check for boucle:todo BEFORE
  # the set_boucle_label boucle:review call.
  run grep -n 'boucle:todo' lib/boucle-ci/worker.sh
  assert_success
  # The guard must be in the terminal section (after the push, near the
  # set_boucle_label boucle:review line).
  guard_line=$(grep -n 'terminal_labels' lib/boucle-ci/worker.sh | head -1 | cut -d: -f1)
  review_line=$(grep -n 'set_boucle_label.*boucle:review' lib/boucle-ci/worker.sh | head -1 | cut -d: -f1)
  [ -n "$guard_line" ] && [ -n "$review_line" ] && [ "$guard_line" -lt "$review_line" ] \
    || { echo "guard (line $guard_line) must precede boucle:review (line $review_line)"; false; }
}

@test "worker: the guard skips boucle:review AND the reviewer chain when an amend is queued" {
  # Extract the guard block and verify it returns 0 (skipping the rest)
  # when boucle:todo is detected, without calling set_boucle_label boucle:review
  # or chain_to_role reviewer. The awk exits BEFORE the set_boucle_label
  # boucle:review line (the guard's return 0 precedes it).
  guard_block=$(awk '
    /Amend-in-flight guard/ { p = 1 }
    p == 1 && /set_boucle_label "\$BOUCLE_ISSUE" "boucle:review"/ { exit }
    p == 1 { print }
  ' lib/boucle-ci/worker.sh)
  [ -n "$guard_block" ] || { echo "guard block not found"; false; }
  echo "$guard_block" | grep -q 'boucle:todo'
  echo "$guard_block" | grep -q 'return 0'
  # The guard must NOT itself call set_boucle_label boucle:review.
  ! echo "$guard_block" | grep -q 'set_boucle_label.*boucle:review'
}

@test "worker: the guard records a health outcome for the amended-in-flight run" {
  # The guard must call boucle_health_outcome so the run is classified
  # (not silently dropped from the health record).
  guard_block=$(awk '
    /Amend-in-flight guard/ { p = 1 }
    p == 1 && /set_boucle_label "\$BOUCLE_ISSUE" "boucle:review"/ { exit }
    p == 1 { print }
  ' lib/boucle-ci/worker.sh)
  echo "$guard_block" | grep -q 'boucle_health_outcome'
  echo "$guard_block" | grep -q 'amended-in-flight'
}

# ── Direct amend recheck (a consumer): the worker's own safety net ──
# The label guard above only fires when the amend-in-flight dispatch
# ALREADY ran and set boucle:todo. On GitHub Actions that dispatch can be
# cancelled before it runs: queued workflow runs are de-duplicated inside
# one concurrency group, and the issues:labeled webhook of the worker's
# own terminal transition enters the same group. Defense-in-depth: the
# worker snapshots the highest note id at job start (BOUCLE_MAX_NOTE_ID)
# and rechecks the issue notes before transitioning — if a NON-boucle
# note arrived during the run, skip boucle:review and re-trigger itself
# as an amend-worker.

extract_recheck_block() {
  awk '
    /Direct amend recheck \(defense-in-depth\)/ { p = 1 }
    p == 1 && /set_boucle_label "\$BOUCLE_ISSUE" "boucle:review"/ { exit }
    p == 1 { print }
  ' lib/boucle-ci/worker.sh
}

@test "worker: the note snapshot and the prompt injection share ONE fetch" {
  # Two separate forge_issue_notes calls would open a window where a
  # human comment lands in one snapshot but not the other.
  run awk '
    /notes_json=\$\(forge_issue_notes "\$BOUCLE_ISSUE"/ { fetch++ }
    /BOUCLE_ISSUE_NOTES=\$\(echo "\$notes_json"/ { notes = 1 }
    /BOUCLE_MAX_NOTE_ID=\$\(echo "\$notes_json"/ { max = 1 }
    END { exit !(fetch == 1 && notes == 1 && max == 1) }
  ' lib/boucle-ci/worker.sh
  assert_success
  run grep -q 'export BOUCLE_MAX_NOTE_ID' lib/boucle-ci/worker.sh
  assert_success
}

@test "worker: the recheck filters on note id > snapshot AND the boucle:agent marker" {
  block=$(extract_recheck_block)
  [ -n "$block" ] || { echo "recheck block not found"; false; }
  echo "$block" | grep -q 'BOUCLE_MAX_NOTE_ID'
  echo "$block" | grep -q '> \$max'
  # boucle's own notes (state, verdicts — all carry the agent marker)
  # must NOT count as amendments, or every run would amend itself.
  echo "$block" | grep -q 'boucle:agent'
  echo "$block" | grep -q '| not'
}

@test "worker: the recheck jq filter counts only new human notes (functional)" {
  # Extract the jq program straight from worker.sh and run it on a
  # fixture: one old human note, one NEW boucle note (agent marker), one
  # NEW human note, one system note. Only the new human note counts.
  filter=$(grep -- '--argjson max' lib/boucle-ci/worker.sh \
    | sed "s/.*BOUCLE_MAX_NOTE_ID\" '//; s/' 2>.*//")
  [ -n "$filter" ] || { echo "recheck jq program not found"; false; }
  fixture='[
    {"id":4,"system":false,"body":"new human amend: wrong SVG, use card-7"},
    {"id":3,"system":false,"body":"boucle state note <!-- boucle:agent -->"},
    {"id":2,"system":false,"body":"old human note"},
    {"id":5,"system":true,"body":"system event"}
  ]'
  run bash -c "printf '%s' '$fixture' | jq -r --argjson max 2 '$filter'"
  assert_success
  assert_output "1"
}

@test "worker: the recheck skips boucle:review and re-triggers the worker as amend" {
  block=$(extract_recheck_block)
  [ -n "$block" ] || { echo "recheck block not found"; false; }
  echo "$block" | grep -q 'set_boucle_label "$BOUCLE_ISSUE" "boucle:todo"'
  echo "$block" | grep -q 'chain_to_role "$BOUCLE_ISSUE" "worker"'
  echo "$block" | grep -q 'BOUCLE_ITERATION=\$((ITERATION + 1))'
  echo "$block" | grep -q 'return 0'
  echo "$block" | grep -q 'boucle_health_outcome'
  echo "$block" | grep -q 'amended-in-flight'
  # The recheck itself must NOT perform the review transition.
  ! echo "$block" | grep -q 'set_boucle_label.*boucle:review'
}

@test "worker: the recheck fails open on a fetch or jq failure" {
  block=$(extract_recheck_block)
  [ -n "$block" ] || { echo "recheck block not found"; false; }
  # A failed refetch yields an empty string; the case-normalization maps
  # anything non-numeric to 0, so the worker proceeds to review instead
  # of looping forever (the dispatch path stays the primary mechanism).
  echo "$block" | grep -q '\*\[!0-9\]\*) new_human_notes=0'
}

@test "worker: the recheck sits AFTER the boucle:todo label guard" {
  # The dispatch path takes precedence when it got there first.
  todo_guard_line=$(grep -n 'Amend-in-flight guard' lib/boucle-ci/worker.sh | head -1 | cut -d: -f1)
  recheck_line=$(grep -n 'Direct amend recheck (defense-in-depth)' lib/boucle-ci/worker.sh | head -1 | cut -d: -f1)
  [ -n "$todo_guard_line" ] && [ -n "$recheck_line" ] && [ "$todo_guard_line" -lt "$recheck_line" ] \
    || { echo "boucle:todo guard ($todo_guard_line) must precede the recheck ($recheck_line)"; false; }
}


# ── Closed-issue guard: merge exemption (GitHub auto-close race, #79) ──

@test "dispatch: merge webhook is NOT skipped on a closed issue (GitHub auto-close race)" {
  # The closed-issue guard must exempt MR_ACTION=merge so catchup can
  # reconcile the label when GitHub auto-closes the issue before the
  # pull_request webhook arrives.
  run grep -q 'ISSUE_STATE" = "closed" \] && \[ "$MR_ACTION" != "merge"' lib/boucle-ci/dispatch.sh
  assert_success
}

@test "dispatch: non-merge MR webhooks ARE still skipped on a closed issue" {
  # The guard still blocks open/update/close/reopen/approved/unapproved
  # on a closed issue (lesson #44 — don't run the loop on a closed issue).
  run grep -q 'ISSUE_STATE" = "closed"' lib/boucle-ci/dispatch.sh
  assert_success
}

# ── Close-path metrics collector (#229) ───────────────────────────────
#
# An issue closed outside the loop's terminal label transition used to leave
# no metrics row, while the retro digest still counted it as a delivery. The
# close webhook is the seam that sees every close; these tests pin the call,
# the row it writes, and the bookkeeping exclusion.

@test "close action: both forges' spellings are recognised" {
  run dispatch_issue_close_action close
  assert_success
  run dispatch_issue_close_action closed
  assert_success
  run dispatch_issue_close_action opened
  assert_failure
  run dispatch_issue_close_action ""
  assert_failure
}

@test "close path: a closed unlabelled issue publishes nothing from the close webhook (#375)" {
  # An issue with no boucle label never entered the loop. Each row is a git
  # push, so the close webhook no longer writes one (#375): the doctor's
  # backstop, doctor_metrics_reconcile_closed, collects the close later.
  origin="$BATS_TEST_TMPDIR/c229.git"
  work="$BATS_TEST_TMPDIR/c229"
  git init -q --bare "$origin"
  git init -q "$work"
  git -C "$work" remote add origin "$origin"
  cd "$work" || return 1
  export BOUCLE_WORKSPACE="$work"
  forge_issue_labels_get() { echo ""; }

  run dispatch_metrics_close_reconcile 42
  assert_success
  assert_output --partial "no boucle label"
  assert_output --partial "doctor"
  run bash -c "git --git-dir='$origin' rev-parse --verify boucle/metrics 2>&1 || echo ABSENT"
  assert_output --partial "ABSENT"
  cd "$BATS_TEST_DIRNAME/.." || true
}

@test "close path: a bookkeeping issue is not measured" {
  # boucle:report / boucle:retro / boucle:board are boucle's own artefacts,
  # not deliveries. They must never enter the coverage denominator as a row.
  origin="$BATS_TEST_TMPDIR/bk.git"
  work="$BATS_TEST_TMPDIR/bk"
  git init -q --bare "$origin"
  git init -q "$work"
  git -C "$work" remote add origin "$origin"
  cd "$work" || return 1
  export BOUCLE_WORKSPACE="$work"
  forge_issue_labels_get() { echo "enhancement,boucle:report"; }

  run dispatch_metrics_close_reconcile 43
  assert_success
  assert_output --partial "bookkeeping"
  run bash -c "git --git-dir='$origin' rev-parse --verify boucle/metrics 2>&1 || echo ABSENT"
  assert_output --partial "ABSENT"
  cd "$BATS_TEST_DIRNAME/.." || true
}

@test "close path: an in-flight loop issue is left to its terminal hook" {
  # boucle:working (or merging, review, ...) means the loop still owns the
  # close. Writing a synthesized row now would shadow the real terminal row
  # when the loop finishes, because the terminal publish is idempotent.
  origin="$BATS_TEST_TMPDIR/inflight.git"
  work="$BATS_TEST_TMPDIR/inflight"
  git init -q --bare "$origin"
  git init -q "$work"
  git -C "$work" remote add origin "$origin"
  cd "$work" || return 1
  export BOUCLE_WORKSPACE="$work"
  forge_issue_labels_get() { echo "boucle:working"; }

  run dispatch_metrics_close_reconcile 44
  assert_success
  assert_output --partial "in-flight boucle state"
  run bash -c "git --git-dir='$origin' rev-parse --verify boucle/metrics 2>&1 || echo ABSENT"
  assert_output --partial "ABSENT"
  cd "$BATS_TEST_DIRNAME/.." || true
}

@test "close path: the guard reconciles BEFORE it no-ops" {
  block=$(awk '/if \[ "\$GUARD_BOT_ASSIGNED" != "true" \]; then/{p=1} p{print} p && /^[[:space:]]*dispatch_noop[[:space:]]*$/{exit}' lib/boucle-ci/dispatch.sh)
  echo "$block" | grep -q 'dispatch_issue_close_action'
  echo "$block" | grep -q 'dispatch_metrics_close_reconcile'
  printf '%s\n' "$block" | awk '/dispatch_metrics_close_reconcile/{r=NR} /dispatch_noop/{n=NR} END{exit !(r && n && r < n)}'
}

# ── new-issue routing: an empty label list is not a failure ───────────

@test "guard shape: an empty label list no longer aborts dispatch" {
  # Regression. dispatch used to run:
  #     LABELS=$(forge_issue_labels_get "$IID")
  #     if [ -z "$LABELS" ]; then echo "ABORT ... exit non-zero"; exit 1; fi
  # A freshly opened issue has no labels, so this aborted on exactly the case
  # the routing table handles as "new issue with no boucle label → triage",
  # making that branch unreachable and leaving every new issue to the doctor's
  # orphan scan minutes later. Observed on a consumer.
  #
  # The old message also lied: forge_issue_labels_get ends in `|| true`, so it
  # never exits non-zero. Its absence is the regression anchor.
  run grep -c 'ABORT — forge_issue_labels_get failed to fetch labels' lib/boucle-ci/dispatch.sh
  assert_output "0"
}

@test "guard shape: the empty-label path probes reachability before aborting" {
  # Empty output means either "no labels" or "the fetch failed" — stdout
  # cannot tell them apart, so the abort must be gated on the issue being
  # unreachable. Scoped to the block itself: an unrelated forge_issue_get
  # call elsewhere in the file (the closed-issue guard has one) must not
  # satisfy this.
  block=$(awk '/LABELS=\$\(forge_issue_labels_get "\$IID"\)/{f=1} f{print} /labels for #\$IID: \$LABELS/{if(f)exit}' lib/boucle-ci/dispatch.sh)
  echo "$block" | grep -q 'forge_issue_get' || {
    echo "no reachability probe inside the empty-label block:"
    echo "$block"
    return 1
  }
}

@test "guard shape: the new-issue-to-triage branch is still reachable" {
  # The branch the old guard made unreachable. Since #124 the catch-all is
  # gone: an unlabeled issue routes to triage ONLY on an explicit open
  # event (GitLab action=open / GitHub action=opened). Any other event
  # (note, update, label change) on an unlabeled issue must NOT re-triage.
  run grep -q 'elif \[ "\$ACTION" = "open" \] || \[ "\$ACTION" = "opened" \]; then' lib/boucle-ci/dispatch.sh
  assert_success
}

# ── Opt-out tombstone (#124): human label removal is NOT re-appropriation ──
# Removing the boucle: labels is the explicit "leave the loop" signal.
# Without the tombstone the removal webhook re-routed the unlabeled issue
# to triage, which re-applied boucle:triage + boucle::status::bot and
# re-assigned the bot — an inescapable ping-pong while any webhook kept
# arriving. The tombstone note is idempotent (posted once, verified against
# the existing notes) and the issue is NEVER re-labeled/re-assigned by the
# unlabeled route. The doctor's unlabeled scan skips tombstones.

# ── Opt-out predicate (pure): human label-removal detection ─────────────

@test "opt-out: GitLab previous-boucle-labels + empty live labels → removed" {
  # GitLab label-change webhook: .changes.labels.previous held boucle:
  # labels as label OBJECTS ({title,...}), the live label list no longer
  # has any → human opt-out. The predicate normalizes objects before the
  # prefix test (a bare startswith on an object raises a jq type error).
  echo '{"changes":{"labels":{"previous":[{"title":"boucle:triage"},{"title":"boucle::status::bot"},{"title":"help-wanted"}]}}}' > "$BATS_TEST_TMPDIR/prev.json"
  run bash -c '
    LABELS=""
    BOUCLE_TRIGGER_PAYLOAD="$1"
    if [ -n "$(jq -r ".changes.labels.previous // empty" "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null)" ]; then
      PREV_HAD_BOUCLE=$(jq -r "[.changes.labels.previous[] | (if type == \"object\" then (.title // .name // \"\") else tostring end) | select(startswith(\"boucle:\"))] | length > 0" "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null) || PREV_HAD_BOUCLE=false
      if [ "$PREV_HAD_BOUCLE" = "true" ] && ! echo "$LABELS" | grep -q "boucle:"; then
        echo removed
      fi
    fi
  ' _ "$BATS_TEST_TMPDIR/prev.json"
  assert_output "removed"
}

@test "opt-out: GitLab previous-boucle-labels + boucle:triage still alive → NOT removed" {
  echo '{"changes":{"labels":{"previous":[{"title":"boucle:triage"}]}}}' > "$BATS_TEST_TMPDIR/prev.json"
  run bash -c '
    LABELS="boucle:triage,help-wanted"
    BOUCLE_TRIGGER_PAYLOAD="$1"
    if [ -n "$(jq -r ".changes.labels.previous // empty" "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null)" ]; then
      PREV_HAD_BOUCLE=$(jq -r "[.changes.labels.previous[] | (if type == \"object\" then (.title // .name // \"\") else tostring end) | select(startswith(\"boucle:\"))] | length > 0" "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null) || PREV_HAD_BOUCLE=false
      if [ "$PREV_HAD_BOUCLE" = "true" ] && ! echo "$LABELS" | grep -q "boucle:"; then
        echo removed
      fi
    fi
  ' _ "$BATS_TEST_TMPDIR/prev.json"
  refute_output --partial "removed"
}

@test "opt-out: GitLab previous-boucle-labels as STRINGS still works (legacy format)" {
  # The fixed predicate also handles the legacy string format — the
  # normalization is (if type == "object" then ... else tostring end).
  echo '{"changes":{"labels":{"previous":["boucle:triage","help-wanted"]}}}' > "$BATS_TEST_TMPDIR/str.json"
  run bash -c '
    LABELS=""
    BOUCLE_TRIGGER_PAYLOAD="$1"
    if [ -n "$(jq -r ".changes.labels.previous // empty" "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null)" ]; then
      PREV_HAD_BOUCLE=$(jq -r "[.changes.labels.previous[] | (if type == \"object\" then (.title // .name // \"\") else tostring end) | select(startswith(\"boucle:\"))] | length > 0" "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null) || PREV_HAD_BOUCLE=false
      if [ "$PREV_HAD_BOUCLE" = "true" ] && ! echo "$LABELS" | grep -q "boucle:"; then
        echo removed
      fi
    fi
  ' _ "$BATS_TEST_TMPDIR/str.json"
  assert_output "removed"
}

@test "regression: GitLab label OBJECTS in changes.labels.previous crash the old predicate but not the fixed one" {
  # GitLab sends label OBJECTS ({title,...}) in changes.labels.previous.
  # The old predicate applied startswith() directly to the elements → jq
  # type error (exit 5) → under set -e the dispatcher died mid-route. The
  # fixed predicate normalizes objects via (.title // .name // "").
  echo '{"changes":{"labels":{"previous":[{"title":"boucle:triage"},{"title":"help-wanted"}]}}}' > "$BATS_TEST_TMPDIR/obj.json"
  # The OLD jq crashes on objects — this is the crash the fix prevents.
  run jq -r '[.changes.labels.previous[] | select(startswith("boucle:"))] | length > 0' "$BATS_TEST_TMPDIR/obj.json"
  assert_failure
  # The FIXED jq handles objects and detects the boucle: labels.
  run jq -r '[.changes.labels.previous[] | (if type == "object" then (.title // .name // "") else tostring end) | select(startswith("boucle:"))] | length > 0' "$BATS_TEST_TMPDIR/obj.json"
  assert_success
  assert_output "true"
}

@test "opt-out: GitHub unlabeled event with a boucle: label and empty live → removed" {
  echo "{\"action\":\"unlabeled\",\"label\":{\"name\":\"boucle:triage\"}}" > "$BATS_TEST_TMPDIR/gh.json"
  run bash -c '
    LABELS=""
    ACTION="unlabeled"
    BOUCLE_TRIGGER_PAYLOAD="$1"
    if [ -n "$(jq -r ".changes.labels.previous // empty" "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null)" ]; then
      PREV_HAD_BOUCLE=$(jq -r "[.changes.labels.previous[] | (if type == \"object\" then (.title // .name // \"\") else tostring end) | select(startswith(\"boucle:\"))] | length > 0" "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null) || PREV_HAD_BOUCLE=false
      if [ "$PREV_HAD_BOUCLE" = "true" ] && ! echo "$LABELS" | grep -q "boucle:"; then
        echo removed
      fi
    elif [ "$ACTION" = "unlabeled" ]; then
      REMOVED_LABEL=$(jq -r ".label.name // empty" "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null) || true
      if echo "$REMOVED_LABEL" | grep -q "^boucle:" && ! echo "$LABELS" | grep -q "boucle:"; then
        echo removed
      fi
    fi
  ' _ "$BATS_TEST_TMPDIR/gh.json"
  assert_output "removed"
}

@test "opt-out: GitHub unlabeled event with boucle:triage still alive → NOT removed" {
  echo "{\"action\":\"unlabeled\",\"label\":{\"name\":\"boucle:triage\"}}" > "$BATS_TEST_TMPDIR/gh.json"
  run bash -c '
    LABELS="boucle:triage"
    ACTION="unlabeled"
    BOUCLE_TRIGGER_PAYLOAD="$1"
    if [ -n "$(jq -r ".changes.labels.previous // empty" "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null)" ]; then
      PREV_HAD_BOUCLE=$(jq -r "[.changes.labels.previous[] | (if type == \"object\" then (.title // .name // \"\") else tostring end) | select(startswith(\"boucle:\"))] | length > 0" "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null) || PREV_HAD_BOUCLE=false
      if [ "$PREV_HAD_BOUCLE" = "true" ] && ! echo "$LABELS" | grep -q "boucle:"; then
        echo removed
      fi
    elif [ "$ACTION" = "unlabeled" ]; then
      REMOVED_LABEL=$(jq -r ".label.name // empty" "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null) || true
      if echo "$REMOVED_LABEL" | grep -q "^boucle:" && ! echo "$LABELS" | grep -q "boucle:"; then
        echo removed
      fi
    fi
  ' _ "$BATS_TEST_TMPDIR/gh.json"
  refute_output --partial "removed"
}

@test "opt-out: GitLab note event on an unlabeled issue without label-change trace → NOT removed" {
  # A plain note (no .changes.labels.previous, no unlabeled action) on an
  # unlabeled issue must not be classified as an opt-out — the human may
  # simply be commenting on an issue that never had boucle labels.
  echo "{\"object_kind\":\"note\",\"object_attributes\":{\"note\":\"hello\"},\"issue\":{\"iid\":7}}" > "$BATS_TEST_TMPDIR/note.json"
  run bash -c '
    LABELS=""
    ACTION=""
    BOUCLE_TRIGGER_PAYLOAD="$1"
    if [ -n "$(jq -r ".changes.labels.previous // empty" "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null)" ]; then
      PREV_HAD_BOUCLE=$(jq -r "[.changes.labels.previous[] | (if type == \"object\" then (.title // .name // \"\") else tostring end) | select(startswith(\"boucle:\"))] | length > 0" "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null) || PREV_HAD_BOUCLE=false
      if [ "$PREV_HAD_BOUCLE" = "true" ] && ! echo "$LABELS" | grep -q "boucle:"; then
        echo removed
      fi
    elif [ "$ACTION" = "unlabeled" ]; then
      REMOVED_LABEL=$(jq -r ".label.name // empty" "$BOUCLE_TRIGGER_PAYLOAD" 2> /dev/null) || true
      if echo "$REMOVED_LABEL" | grep -q "^boucle:" && ! echo "$LABELS" | grep -q "boucle:"; then
        echo removed
      fi
    fi
  ' _ "$BATS_TEST_TMPDIR/note.json"
  refute_output --partial "removed"
}

# ── Opt-out routing: the dispatch branch posts the tombstone once ──────

opt_out_routing() {
  local notes="$1"
  # Replicates the dispatch opt-out branch (posting side).
  if ! printf '%s' "$notes" | grep -q 'boucle:opt-out'; then
    forge_issue_note "$IID" "tombstone"
  fi
}

@test "opt-out: the tombstone note is posted when no marker exists yet" {
  # The posting side must be gated on the marker being absent from the
  # existing notes — otherwise every label-churn webhook posts another note.
  POSTED=""
  forge_issue_note() { POSTED="$1"; }
  IID=7
  opt_out_routing '[]'
  [ "$POSTED" = "7" ]
}

@test "opt-out: the tombstone note is NOT posted when the marker already exists (idempotent)" {
  POSTED=""
  forge_issue_note() { POSTED="$1"; }
  IID=7
  opt_out_routing '[{"body":"<!-- boucle:opt-out v=1 --> sortie de boucle"}]'
  [ -z "$POSTED" ]
}

# ── Unlabeled routing contract (#124): only open/opened events triage ──

unlabeled_decision() {
  local action="$1"
  if [ "$action" = "open" ] || [ "$action" = "opened" ]; then
    dispatch_auto_entry_enabled && echo triage || echo noop
  else
    echo noop
  fi
}

@test "unlabeled: GitLab open event on an unlabeled issue routes to triage in auto mode" {
  BOUCLE_ENTRY_MODE=auto run unlabeled_decision "open"
  assert_output "triage"
}

@test "unlabeled: GitHub opened event on an unlabeled issue routes to triage in auto mode" {
  BOUCLE_ENTRY_MODE=auto run unlabeled_decision "opened"
  assert_output "triage"
}

# ── Entry policy: the loop is opt-in by default ───────────────────────
# A plain issue in a shared tracker is not a work order. Until this gate
# existed, opening ANY issue in a project running boucle got it triaged,
# labelled boucle:triage + boucle::status::bot, assigned to the bot and
# answered with a spec — a colleague's bug report, a note-to-self, a
# duplicate. Opting IN is one label; opting OUT of an appropriation you
# never asked for is a tombstone (#124) and a cleanup.

@test "entry policy: default (unset) is opt-in — a new issue does NOT enter the loop" {
  unset BOUCLE_ENTRY_MODE
  run unlabeled_decision "open"
  assert_output "noop"
  run unlabeled_decision "opened"
  assert_output "noop"
}

@test "entry policy: BOUCLE_ENTRY_MODE=label is opt-in" {
  BOUCLE_ENTRY_MODE=label run unlabeled_decision "open"
  assert_output "noop"
}

@test "entry policy: dispatch_auto_entry_enabled is true only for auto" {
  BOUCLE_ENTRY_MODE=auto run dispatch_auto_entry_enabled
  assert_success
  BOUCLE_ENTRY_MODE=AUTO run dispatch_auto_entry_enabled
  assert_success
  BOUCLE_ENTRY_MODE=label run dispatch_auto_entry_enabled
  assert_failure
}

@test "entry policy: an unset, empty or misspelled mode falls back to opt-in" {
  # The quiet mode is the safe fallback: a typo in a CI variable must not
  # silently re-enable mass appropriation.
  unset BOUCLE_ENTRY_MODE
  run dispatch_auto_entry_enabled
  assert_failure
  BOUCLE_ENTRY_MODE="" run dispatch_auto_entry_enabled
  assert_failure
  BOUCLE_ENTRY_MODE="atuo" run dispatch_auto_entry_enabled
  assert_failure
  BOUCLE_ENTRY_MODE="true" run dispatch_auto_entry_enabled
  assert_failure
}

@test "entry policy: the open-event branch is gated on dispatch_auto_entry_enabled" {
  # Guard shape: the gate must live INSIDE the open/opened branch, and the
  # opt-in path must leave via dispatch_noop — never via set_boucle_label
  # or chain_to_role.
  block=$(awk '
    /^  elif \[ "\$ACTION" = "open" \] \|\| \[ "\$ACTION" = "opened" \]; then$/ { p = 1 }
    p { print }
    p && /^  fi$/ { exit }
  ' lib/boucle-ci/dispatch.sh)
  [ -n "$block" ] || { echo "open-event branch not found"; false; }
  echo "$block" | grep -q 'dispatch_auto_entry_enabled'
  echo "$block" | grep -q 'SHOULD_TRIAGE=true'
  echo "$block" | grep -q 'dispatch_noop'
  run grep -q 'set_boucle_label' <<< "$block"
  assert_failure
  run grep -q 'chain_to_role' <<< "$block"
  assert_failure
}

# ── Bot assignment: the OTHER way into the loop, on both forges ───────
#
# With BOUCLE_ENTRY_MODE defaulting to opt-in, assignment is load-bearing:
# README.md and SKILL.md both promise "add boucle:triage OR assign the bot",
# and the open-event route no longer covers for a broken one.
#
# It was broken on GitHub, structurally and twice over. The old test was
#     [ "$ACTION" = "update" ] && .changes.assignees.current/previous
# but GitHub sends action=assigned (never "update") and has no `changes`
# object at all — it sends `.assignee`, the single user just assigned. So
# the predicate was false on every GitHub payload, and assigning the bot
# there did nothing. Auto-triage-on-open hid it.

@test "bot assignment: GitLab update + assignees change is an assignment" {
  echo '{"object_kind":"issue","object_attributes":{"action":"update"},"changes":{"assignees":{"previous":[],"current":[{"id":42,"username":"up-bot"}]}}}' > "$PAYLOAD"
  BOUCLE_TRIGGER_PAYLOAD="$PAYLOAD" BOUCLE_BOT_ID=42 run dispatch_bot_just_assigned "update"
  assert_success
}

@test "bot assignment: GitLab already-assigned is NOT a new assignment" {
  # The bot in BOTH lists means this event is some later edit that happens
  # to carry the same assignee — not the transition.
  echo '{"object_kind":"issue","object_attributes":{"action":"update"},"changes":{"assignees":{"previous":[{"id":42,"username":"up-bot"}],"current":[{"id":42,"username":"up-bot"}]}}}' > "$PAYLOAD"
  BOUCLE_TRIGGER_PAYLOAD="$PAYLOAD" BOUCLE_BOT_ID=42 run dispatch_bot_just_assigned "update"
  assert_failure
}

@test "bot assignment: GitLab someone else assigned is not the bot" {
  echo '{"object_kind":"issue","object_attributes":{"action":"update"},"changes":{"assignees":{"previous":[],"current":[{"id":7,"username":"alice"}]}}}' > "$PAYLOAD"
  BOUCLE_TRIGGER_PAYLOAD="$PAYLOAD" BOUCLE_BOT_ID=42 run dispatch_bot_just_assigned "update"
  assert_failure
}

@test "bot assignment: GitLab falls back to the username when no numeric id" {
  echo '{"object_kind":"issue","object_attributes":{"action":"update"},"changes":{"assignees":{"previous":[],"current":[{"username":"up-bot"}]}}}' > "$PAYLOAD"
  BOUCLE_TRIGGER_PAYLOAD="$PAYLOAD" BOUCLE_BOT_USERNAME=up-bot run dispatch_bot_just_assigned "update"
  assert_success
}

@test "bot assignment: GitHub assigned + .assignee is an assignment (regression)" {
  # The case that never worked: no `changes` object, action is "assigned".
  echo '{"action":"assigned","issue":{"number":7},"assignee":{"login":"up-bot","id":99}}' > "$PAYLOAD"
  BOUCLE_TRIGGER_PAYLOAD="$PAYLOAD" BOUCLE_BOT_USERNAME=up-bot run dispatch_bot_just_assigned "assigned"
  assert_success
}

@test "bot assignment: GitHub matches on the bot id when the login differs" {
  echo '{"action":"assigned","issue":{"number":7},"assignee":{"login":"some-app[bot]","id":99}}' > "$PAYLOAD"
  BOUCLE_TRIGGER_PAYLOAD="$PAYLOAD" BOUCLE_BOT_USERNAME=up-bot BOUCLE_BOT_ID=99 run dispatch_bot_just_assigned "assigned"
  assert_success
}

@test "bot assignment: GitHub someone else assigned is not the bot" {
  echo '{"action":"assigned","issue":{"number":7},"assignee":{"login":"alice","id":7}}' > "$PAYLOAD"
  BOUCLE_TRIGGER_PAYLOAD="$PAYLOAD" BOUCLE_BOT_USERNAME=up-bot BOUCLE_BOT_ID=99 run dispatch_bot_just_assigned "assigned"
  assert_failure
}

@test "bot assignment: GitHub unassigned is not an assignment" {
  echo '{"action":"unassigned","issue":{"number":7},"assignee":{"login":"up-bot","id":99}}' > "$PAYLOAD"
  BOUCLE_TRIGGER_PAYLOAD="$PAYLOAD" BOUCLE_BOT_USERNAME=up-bot run dispatch_bot_just_assigned "unassigned"
  assert_failure
}

@test "bot assignment: an unreadable payload declines rather than entering" {
  # The payload file can vanish mid-job (jq exit 5).
  # "No assignment" is the safe degradation: it declines to enter the loop
  # rather than entering it on a payload nobody could read.
  BOUCLE_TRIGGER_PAYLOAD="$BATS_TEST_TMPDIR/gone.json" run dispatch_bot_just_assigned "assigned"
  assert_failure
  BOUCLE_TRIGGER_PAYLOAD="" run dispatch_bot_just_assigned "assigned"
  assert_failure
}

@test "bot assignment: both call sites use the shared predicate" {
  # The closed-issue guard and the main routing block each carried their own
  # copy of the four jq reads. Two copies of a forge-shape test is how one
  # of them ends up fixed and the other not.
  run grep -c 'dispatch_bot_just_assigned' lib/boucle-ci/dispatch.sh
  refute_output "0"
  # No inline copy left behind.
  run grep -c 'GUARD_BOT_IN_CURRENT' lib/boucle-ci/dispatch.sh
  assert_output "0"
  run grep -c 'BOT_IN_PREVIOUS' lib/boucle-ci/dispatch.sh
  assert_output "0"
}

@test "bot assignment: the closed-issue guard reads BOTH action shapes" {
  # .object_attributes.action is GitLab's, .action is GitHub's. Reading
  # only the first made the guard blind on GitHub.
  block=$(awk '/Closed-issue guard for issue webhooks/{p=1} p{print} p && /GUARD_BOT_ASSIGNED" != "true"/{exit}' lib/boucle-ci/dispatch.sh)
  echo "$block" | grep -q 'object_attributes.action // .action'
}

@test "entry policy: boucle's own issue creators pass boucle:triage at creation" {
  # Opt-in mode must not strand the issues boucle opens for itself:
  # schedules, triage sub-issues and the e2e follow-up. They route on the
  # LABEL branch, never on the open-event branch, because every one of them
  # passes boucle:triage to forge_issue_create.
  # schedules: the label list is built one line above the create call.
  grep -q 'all_labels="boucle:triage,boucle:scheduled"' lib/boucle.sh
  grep -q 'forge_issue_create .*"boucle:triage,' lib/boucle-ci/triage.sh
  grep -q 'forge_issue_create .*"boucle:triage,' lib/boucle-ci/e2e.sh
}

@test "unlabeled: a note event on an unlabeled issue does NOT triage (#124)" {
  run unlabeled_decision "note"
  assert_output "noop"
}

@test "unlabeled: an update event on an unlabeled issue does NOT triage (#124)" {
  run unlabeled_decision "update"
  assert_output "noop"
}

@test "unlabeled: a label event on an unlabeled issue does NOT triage (#124)" {
  run unlabeled_decision "labeled"
  assert_output "noop"
}

@test "unlabeled: the dispatch branch never re-labels or re-assigns on opt-out" {
  # The opt-out branch must exit via dispatch_noop before any
  # set_boucle_label / chain_to_role can fire.
  block=$(awk '/Human opt-out tombstone/{p=1} p{print} p && /^  if echo "\$LABELS" \| grep -q "boucle:triage"; then$/{exit}' lib/boucle-ci/dispatch.sh)
  echo "$block" | grep -q 'BOUCLE_LABELS_REMOVED'
  echo "$block" | grep -q 'dispatch_noop'
  # No re-label / no role chain inside the tombstone branch itself.
  run grep -q 'set_boucle_label' <<< "$block"
  assert_failure
  run grep -q 'chain_to_role' <<< "$block"
  assert_failure
  run grep -q '\.boucle-issue' <<< "$block"
  assert_failure
}

@test "unlabeled: the dispatch branch is reachable on unlabeled events" {
  # The tombstone must sit BEFORE the label routing (any unlabeled event
  # reaches it) and AFTER the board check. The routing anchor is the
  # boucle:triage branch that FOLLOWS the tombstone block (an earlier
  # grep in the BOT_JUST_ASSIGNED block precedes it — use tail).
  tombstone_line=$(grep -n 'Human opt-out tombstone' lib/boucle-ci/dispatch.sh | head -1 | cut -d: -f1)
  board_line=$(grep -n 'boucle status board' lib/boucle-ci/dispatch.sh | head -1 | cut -d: -f1)
  triage_line=$(grep -n 'grep -q "boucle:triage"' lib/boucle-ci/dispatch.sh | tail -1 | cut -d: -f1)
  [ -n "$tombstone_line" ] && [ -n "$board_line" ] && [ -n "$triage_line" ]
  [ "$board_line" -lt "$tombstone_line" ] && [ "$tombstone_line" -lt "$triage_line" ]
}

@test "unlabeled: GitHub label-change payloads carry the removed label in .label.name" {
  # The GitHub `issues: unlabeled` event shape the opt-out branch reads.
  run grep -q 'unlabeled' lib/boucle-ci/dispatch.sh
  assert_success
}

# ── Empty-body note guard (defense in depth) ──────────────────────────
# A note event with no body (deleted note, stripped/restricted payload)
# carries no human intent. It must exit as a no-op, like a system note,
# instead of falling through to the label/issue routing below.

extract_empty_body_guard() {
  awk '/# ── Empty-body note \(deleted\/absent payload\)/{p=1} p{print} p && /^    fi$/{exit}' lib/boucle-ci/dispatch.sh
}

@test "dispatch: a note event with an empty body is a no-op" {
  guard=$(extract_empty_body_guard)
  [ -n "$guard" ] || {
    echo "empty-body note guard not found"
    false
  }
  echo '{"object_kind":"note","object_attributes":{"note":""}}' > "$PAYLOAD"
  OBJECT_KIND=note
  NOTE_BODY=$(BOUCLE_TRIGGER_PAYLOAD="$PAYLOAD" dispatch_note_body)
  [ -z "$NOTE_BODY" ]
  NOOP=0
  dispatch_noop() { NOOP=1; }
  eval "$guard"
  [ "$NOOP" = "1" ]
}

@test "dispatch: a note event with a human body still routes past the guard" {
  guard=$(extract_empty_body_guard)
  echo '{"object_kind":"note","object_attributes":{"note":"please add dark mode"}}' > "$PAYLOAD"
  OBJECT_KIND=note
  NOTE_BODY=$(BOUCLE_TRIGGER_PAYLOAD="$PAYLOAD" dispatch_note_body)
  NOOP=0
  dispatch_noop() { NOOP=1; }
  eval "$guard"
  [ "$NOOP" = "0" ]
}

@test "guard shape: the empty-body note guard follows the system-note filter" {
  sys_line=$(grep -n 'NOTE_SYSTEM=.*object_attributes.system' lib/boucle-ci/dispatch.sh | head -1 | cut -d: -f1)
  empty_line=$(grep -n 'Note with empty body' lib/boucle-ci/dispatch.sh | head -1 | cut -d: -f1)
  cmd_line=$(grep -n '/boucle command parser' lib/boucle-ci/dispatch.sh | head -1 | cut -d: -f1)
  [ -n "$sys_line" ] && [ -n "$empty_line" ] && [ -n "$cmd_line" ]
  [ "$sys_line" -lt "$empty_line" ] && [ "$empty_line" -lt "$cmd_line" ]
}

# ── MR-note source branch: a missing payload field must not kill dispatch ─
# #285: `MR_NOTE_SOURCE_BRANCH` was assigned only in the GitHub normalisation
# arm and, conditionally, on the GitLab path. A GitLab note payload carrying
# .merge_request.iid without .merge_request.source_branch left it UNset, and
# the skip log's bare `$MR_NOTE_SOURCE_BRANCH` died on "unbound variable"
# under `set -u` — a clean "not a boucle branch, skipping" became a dead
# dispatch job that lost every event in the delivery. These run
# boucle_ci_dispatch end to end with the forge layer stubbed, so the real
# routing (not a grep of its shape) is exercised.

run_dispatch_note_payload() {
  local json="$1"
  # Labels the issue carries at dispatch time. Default = loop-owned (the
  # worker could only have run on a labelled issue); pass "" or non-boucle
  # labels to exercise the ownership guard (#311).
  local labels="${2-boucle:working,boucle::status::bot}"
  # Issue state at dispatch time. Default = opened; pass "closed" to
  # exercise the closed-issue guard on the MR-note path.
  local state="${3-opened}"
  local dir="$BATS_TEST_TMPDIR/dispatch-note"
  mkdir -p "$dir"
  printf '%s' "$json" > "$dir/payload.json"
  rm -f "$dir/.boucle-noop" "$dir/.boucle-issue" \
    "$dir/mr-note.log" "$dir/issue-note.log" "$dir/labels-set.log"
  (
    cd "$dir" || return 1
    env -i \
      PATH="$PATH" \
      BOUCLE_HOME="$BOUCLE_HOME" \
      BOUCLE_FORGE=gitlab \
      MOCK_LABELS="$labels" \
      MOCK_ISSUE_STATE="$state" \
      BOUCLE_TRIGGER_PAYLOAD="$dir/payload.json" \
      bash -c '
        set -euo pipefail
        source "$BOUCLE_HOME/bin/forge/common.sh"
        source "$BOUCLE_HOME/lib/boucle.sh"
        source "$BOUCLE_HOME/lib/boucle-ci/dispatch.sh"
        boucle_mono_user() { return 0; }
        forge_issue_labels_get() { printf "%s\n" "${MOCK_LABELS:-}"; }
        forge_issue_get() { printf "{\"state\":\"%s\"}\n" "${MOCK_ISSUE_STATE:-opened}"; }
        forge_mr_notes() { printf "[]\n"; }
        forge_mr_note() { printf "MRNOTE %s\n" "$2" >> mr-note.log; }
        forge_issue_note() { printf "ISSUENOTE %s\n" "$2" >> issue-note.log; }
        forge_issue_labels_set() { printf "SETLABELS %s %s\n" "$1" "$2" >> labels-set.log; }
        boucle_board_upsert() { :; }
        chain_to_role() { printf "CHAIN %s %s\n" "$1" "$2"; }
        boucle_ci_dispatch
      '
  )
}

@test "MR note: a GitLab payload with no .merge_request.source_branch skips without an unbound-variable crash (#285)" {
  run run_dispatch_note_payload '{"object_kind":"note","object_attributes":{"note":"please fix","noteable_type":"MergeRequest"},"merge_request":{"iid":7},"user":{"username":"alice"}}'
  assert_success
  refute_output --partial "unbound variable"
  assert_output --partial "[boucle] skip:"
  assert_output --partial "no source_branch in the payload"
  [ -f "$BATS_TEST_TMPDIR/dispatch-note/.boucle-noop" ]
}

@test "MR note: an empty .merge_request.source_branch names the missing field, not a foreign branch (#285)" {
  run run_dispatch_note_payload '{"object_kind":"note","object_attributes":{"note":"please fix","noteable_type":"MergeRequest"},"merge_request":{"iid":7,"source_branch":""},"user":{"username":"alice"}}'
  assert_success
  assert_output --partial "[boucle] skip:"
  assert_output --partial "no source_branch in the payload"
  refute_output --partial "is not a boucle branch"
  [ -f "$BATS_TEST_TMPDIR/dispatch-note/.boucle-noop" ]
}

@test "MR note: a non-boucle source_branch still logs the foreign-branch message (#285)" {
  # The two messages must stay distinct: a present-but-foreign branch is a
  # different operator problem from a missing payload field.
  run run_dispatch_note_payload '{"object_kind":"note","object_attributes":{"note":"please fix","noteable_type":"MergeRequest"},"merge_request":{"iid":7,"source_branch":"feature/foo"},"user":{"username":"alice"}}'
  assert_success
  assert_output --partial "[boucle] skip:"
  assert_output --partial "source_branch 'feature/foo' is not a boucle branch"
  refute_output --partial "no source_branch in the payload"
  [ -f "$BATS_TEST_TMPDIR/dispatch-note/.boucle-noop" ]
}

@test "MR note: a boucle/<iid>-<slug> branch on a loop-owned issue still re-triggers the worker (#285)" {
  run run_dispatch_note_payload '{"object_kind":"note","object_attributes":{"note":"please fix","noteable_type":"MergeRequest"},"merge_request":{"iid":7,"source_branch":"boucle/123-slug"},"user":{"username":"alice"}}' "boucle:working,boucle::status::bot"
  assert_success
  assert_output --partial "re-triggering worker with feedback"
  assert_output --partial "CHAIN 123 worker"
  [ -f "$BATS_TEST_TMPDIR/dispatch-note/.boucle-noop" ]
}

# ── Human feedback at boucle:review / boucle:approval (consumer issue #432)
# Consumer issue #432: the issue sat at boucle:approval (reviewer PASS'd, the MR
# waiting for the human). A human comment on the ISSUE logged
# "No action needed" — silently ignored. Re-assigning the bot (the
# documented "wake the loop" gesture) hit the BOT_JUST_ASSIGNED skip that
# treated boucle:approval as an active state — silently ignored again.
#
# Both signals are the human taking the issue back: they must route like a
# comment on boucle:human — relabel to boucle:todo and re-trigger the
# worker, which reuses the existing branch/MR. Never a silent no-op.

# Run boucle_ci_dispatch end to end with the forge layer stubbed, on an
# issue event with a caller-chosen live label list. The stubs print the
# state transitions (SETLABELS / CHAIN) so the test asserts on the real
# routing, not on a grep of its shape.
run_dispatch_issue_event() {
  local json="$1" labels="$2"
  local dir="$BATS_TEST_TMPDIR/dispatch-issue"
  mkdir -p "$dir"
  printf '%s' "$json" > "$dir/payload.json"
  rm -f "$dir/.boucle-noop" "$dir/.boucle-issue"
  (
    cd "$dir" || return 1
    env -i \
      PATH="$PATH" \
      BOUCLE_HOME="$BOUCLE_HOME" \
      BOUCLE_FORGE=gitlab \
      BOUCLE_TRIGGER_PAYLOAD="$dir/payload.json" \
      BOUCLE_BOT_USERNAME=up-bot \
      BOUCLE_BOT_ID=42 \
      BOUCLE_FORGE_HOST=gitlab.example \
      BOUCLE_PROJECT_ID=1 \
      DISPATCH_TEST_LABELS="$labels" \
      bash -c '
        set -euo pipefail
        source "$BOUCLE_HOME/bin/forge/common.sh"
        source "$BOUCLE_HOME/lib/boucle.sh"
        source "$BOUCLE_HOME/lib/boucle-ci/command.sh"
        source "$BOUCLE_HOME/lib/boucle-ci/dispatch.sh"
        forge_issue_labels_get() { printf "%s\n" "$DISPATCH_TEST_LABELS"; }
        forge_issue_get() { printf "{\"state\":\"opened\",\"title\":\"t\",\"description\":\"\"}\n"; }
        forge_issue_notes() { printf "[]\n"; }
        forge_issue_note() { :; }
        forge_issue_assign() { :; }
        forge_issue_labels_set() { printf "SETLABELS %s %s\n" "$1" "$2"; }
        forge_mr_notes() { printf "[]\n"; }
        forge_trigger_role() { printf "CHAIN %s %s\n" "$1" "$2"; }
        boucle_notify() { :; }
        boucle_board_upsert() { :; }
        boucle_ci_dispatch
      '
  )
}

# GitLab shapes: an issue note and an issue update carrying the assignment.
ISSUE_NOTE_JSON='{"object_kind":"note","object_attributes":{"note":"please also cover the mobile layout","noteable_type":"Issue"},"issue":{"iid":432},"user":{"username":"alice"}}'
BOT_ASSIGNED_JSON='{"object_kind":"issue","object_attributes":{"action":"update","iid":432},"changes":{"assignees":{"previous":[],"current":[{"id":42,"username":"up-bot"}]}},"user":{"username":"alice"}}'

@test "approval: a human note on the issue re-triggers the worker (consumer issue #432)" {
  run run_dispatch_issue_event "$ISSUE_NOTE_JSON" "boucle:approval,boucle::status::human,size:s"
  assert_success
  refute_output --partial "No action needed"
  # Relabel to boucle:todo + bot status, preserving the non-boucle labels...
  assert_output --partial "SETLABELS 432 size:s,boucle:todo,boucle::status::bot"
  # ...then chain the worker (it reuses the existing branch/MR).
  assert_output --partial "CHAIN 432 worker"
  [ -f "$BATS_TEST_TMPDIR/dispatch-issue/.boucle-noop" ]
}

@test "review: a human note on the issue re-triggers the worker" {
  run run_dispatch_issue_event "$ISSUE_NOTE_JSON" "boucle:review,boucle::status::bot,size:s"
  assert_success
  refute_output --partial "No action needed"
  assert_output --partial "SETLABELS 432 size:s,boucle:todo,boucle::status::bot"
  assert_output --partial "CHAIN 432 worker"
}

@test "approval: bot re-assignment by a human re-triggers the worker, not triage (consumer issue #432)" {
  run run_dispatch_issue_event "$BOT_ASSIGNED_JSON" "boucle:approval,boucle::status::human,size:s"
  assert_success
  refute_output --partial "skipping"
  # Triage would re-post a spec over an implementation that already exists.
  refute_output --partial "boucle:triage"
  assert_output --partial "CHAIN 432 worker"
  refute_output --partial "CHAIN 432 triage"
  [ ! -f "$BATS_TEST_TMPDIR/dispatch-issue/.boucle-issue" ]
  [ -f "$BATS_TEST_TMPDIR/dispatch-issue/.boucle-noop" ]
}

@test "approval: a bot-authored note is still discarded by the anti-loop guards" {
  # Bot mode: the identity guard filters it before routing.
  run run_dispatch_issue_event '{"object_kind":"note","object_attributes":{"note":"boucle state","noteable_type":"Issue"},"issue":{"iid":432},"user":{"username":"up-bot"}}' "boucle:approval,boucle::status::human"
  assert_success
  refute_output --partial "CHAIN"
  [ -f "$BATS_TEST_TMPDIR/dispatch-issue/.boucle-noop" ]
}

@test "approval: an emoji award does not trigger work (only a text note does)" {
  run run_dispatch_issue_event '{"object_kind":"emoji","object_attributes":{"name":"thumbsup","action":"award","awardable_type":"Note"},"issue":{"iid":432},"user":{"username":"alice"}}' "boucle:approval,boucle::status::human"
  assert_success
  refute_output --partial "CHAIN"
  assert_output --partial "No action needed"
}

@test "working: bot re-assignment is still skipped (in-flight state untouched)" {
  run run_dispatch_issue_event "$BOT_ASSIGNED_JSON" "boucle:working,boucle::status::bot"
  assert_success
  assert_output --partial "active/terminal boucle state"
  refute_output --partial "CHAIN"
}

@test "merging: a human note on the issue is still a no-op" {
  run run_dispatch_issue_event "$ISSUE_NOTE_JSON" "boucle:merging,boucle::status::bot"
  assert_success
  assert_output --partial "No action needed"
  refute_output --partial "CHAIN"
}

@test "review/approval: the note branch sits after boucle:working and before the open fallthrough" {
  # Precedence: boucle:human first, then working (in-flight amend), then the
  # review/approval feedback branch, then the unlabeled open route. A branch
  # placed earlier would shadow a more specific state; later would let an
  # open event on a labelled issue slip through the label routing.
  run awk '
    /elif echo "\$LABELS" \| grep -q "boucle:working"; then/ { working = NR }
    /elif echo "\$LABELS" \| grep -qE "boucle:\(review\|approval\)"; then/ { ra = NR }
    /elif \[ "\$ACTION" = "open" \] \|\| \[ "\$ACTION" = "opened" \]; then/ { open = NR }
    END { exit !(working > 0 && ra > working && open > ra) }
  ' lib/boucle-ci/dispatch.sh
  assert_success
}
@test "MR note: a ref-qualified boucle branch is normalized, not treated as foreign (#305)" {
  # A forge API can return the branch as refs/heads/boucle/<iid>-<slug>.
  # boucle_branch_issue_iid strips the ref and loop prefixes, so the note
  # still re-triggers the worker instead of skipping a valid branch.
  run run_dispatch_note_payload '{"object_kind":"note","object_attributes":{"note":"please fix","noteable_type":"MergeRequest"},"merge_request":{"iid":7,"source_branch":"refs/heads/boucle/123-slug"},"user":{"username":"alice"}}'
  assert_success
  refute_output --partial "not a boucle branch"
  assert_output --partial "re-triggering worker with feedback"
  assert_output --partial "CHAIN 123 worker"
  [ -f "$BATS_TEST_TMPDIR/dispatch-note/.boucle-noop" ]
}

# ── MR-note loop-ownership guard (#311) ──────────────────────────────
# A `boucle/<iid>` branch name is a naming convention, NOT ownership: the
# consumer charter mandates that interactive harness MRs also commit on
# `boucle/<iid>-<slug>` so the merger can resolve them. A note on such an
# MR must not summon the worker when the issue carries no boucle label —
# that hijacks work the loop was never handed, labels the issue, assigns
# the bot and opens a duplicate MR.

@test "MR note: a boucle-named MR on an unlabelled issue does not summon the worker (#311)" {
  run run_dispatch_note_payload '{"object_kind":"note","object_attributes":{"note":"CI verte sur les deux pipelines","noteable_type":"MergeRequest"},"merge_request":{"iid":519,"source_branch":"boucle/437-404-mentions-legales-liens"},"user":{"username":"alice"}}' ""
  assert_success
  assert_output --partial "carries no boucle label"
  assert_output --partial "not the loop's"
  refute_output --partial "re-triggering worker with feedback"
  refute_output --partial "CHAIN 437 worker"
  [ -f "$BATS_TEST_TMPDIR/dispatch-note/.boucle-noop" ]
}

@test "MR note: non-boucle labels only do not summon the worker (#311)" {
  run run_dispatch_note_payload '{"object_kind":"note","object_attributes":{"note":"please fix","noteable_type":"MergeRequest"},"merge_request":{"iid":519,"source_branch":"boucle/437-slug"},"user":{"username":"alice"}}' "bug,enhancement"
  assert_success
  assert_output --partial "carries no boucle label"
  refute_output --partial "CHAIN 437 worker"
  [ -f "$BATS_TEST_TMPDIR/dispatch-note/.boucle-noop" ]
}

@test "MR note: a gross-axis boucle label alone proves loop ownership (#311)" {
  run run_dispatch_note_payload '{"object_kind":"note","object_attributes":{"note":"please fix","noteable_type":"MergeRequest"},"merge_request":{"iid":519,"source_branch":"boucle/437-slug"},"user":{"username":"alice"}}' "boucle::status::bot"
  assert_success
  assert_output --partial "re-triggering worker with feedback"
  assert_output --partial "CHAIN 437 worker"
}

# ── MR-note closed-issue guard (closed issue + open MR) ──────────────────
# A human commented "resolve the conflicts" on an open MR whose issue was
# already closed (the work had landed via a sibling MR). The MR-note path
# had no closed-issue guard: it relabelled the CLOSED issue to boucle:todo
# and chained a worker that refuses to run on a closed issue — a no-op
# pipeline, corrupted labels, and zero feedback to the human. The guard
# must skip BEFORE any label write or role chain, and tell the human on the
# MR why nothing happened.

@test "MR note: a closed issue is not relabelled and does not summon the worker" {
  run run_dispatch_note_payload '{"object_kind":"note","object_attributes":{"note":"resolve the conflicts","noteable_type":"MergeRequest"},"merge_request":{"iid":522,"source_branch":"boucle/440-slug"},"user":{"username":"alice"}}' "boucle:review,boucle::status::bot" "closed"
  assert_success
  assert_output --partial "closed"
  refute_output --partial "re-triggering worker with feedback"
  refute_output --partial "CHAIN 440 worker"
  # No label mutation on a closed issue (the bug wrote boucle:todo).
  [ ! -f "$BATS_TEST_TMPDIR/dispatch-note/labels-set.log" ]
  # The human gets an explanatory note ON THE MR, not silence.
  [ -f "$BATS_TEST_TMPDIR/dispatch-note/mr-note.log" ]
  run cat "$BATS_TEST_TMPDIR/dispatch-note/mr-note.log"
  assert_output --partial "closed"
  # ...and nothing is posted to the issue itself.
  [ ! -f "$BATS_TEST_TMPDIR/dispatch-note/issue-note.log" ]
  [ -f "$BATS_TEST_TMPDIR/dispatch-note/.boucle-noop" ]
}

@test "MR note: a closed issue at boucle:approval does not trigger the merger on 'approved'" {
  # The closed guard must run BEFORE the merge-gate approval branch, or an
  # 'approved' comment on a closed issue's MR would chain the merger.
  run run_dispatch_note_payload '{"object_kind":"note","object_attributes":{"note":"approved","noteable_type":"MergeRequest"},"merge_request":{"iid":522,"source_branch":"boucle/440-slug"},"user":{"username":"alice"}}' "boucle:approval,boucle::status::bot" "closed"
  assert_success
  assert_output --partial "closed"
  refute_output --partial "triggering merger"
  refute_output --partial "CHAIN 440 merger"
  refute_output --partial "CHAIN 440 worker"
  [ ! -f "$BATS_TEST_TMPDIR/dispatch-note/labels-set.log" ]
  [ -f "$BATS_TEST_TMPDIR/dispatch-note/.boucle-noop" ]
}

@test "MR note: an OPEN loop-owned issue still re-triggers the worker (closed-guard positive control)" {
  run run_dispatch_note_payload '{"object_kind":"note","object_attributes":{"note":"please fix","noteable_type":"MergeRequest"},"merge_request":{"iid":522,"source_branch":"boucle/440-slug"},"user":{"username":"alice"}}' "boucle:review,boucle::status::bot" "opened"
  assert_success
  assert_output --partial "re-triggering worker with feedback"
  assert_output --partial "CHAIN 440 worker"
  [ -f "$BATS_TEST_TMPDIR/dispatch-note/.boucle-noop" ]
}

# ── boucle:human without prior worker work (issue #289) ──────────────────
# A human note on an issue at boucle:human used to launch the worker
# unconditionally. That branch assumes boucle:human was reached AFTER a
# worker run (feedback on an implementation). But an issue can sit at
# boucle:human with no spec ever approved and no worker run (triage itself
# escalates there pre-implementation; an author can swap
# boucle:spec-review for boucle:human). There, the comment must re-trigger
# TRIAGE — the worker would otherwise implement an unapproved spec.
#
# dispatch_human_note_work_exists <iid> decides: 0 = a worker run left a
# durable trace (MR on boucle/<iid>[-slug] in any state, remote branch
# boucle/<iid>[-slug], or a note carrying the state marker); 1 = no trace,
# INCLUDING when the forge lookup fails or answers nothing.

human_work_stubs_none() {
  forge_mr_lookup_by_branch() { echo ""; }
  forge_branch_list() { echo ""; }
  forge_issue_notes() { echo "[]"; }
}

extract_human_note_block() {
  awk '
    /^  elif echo "\$LABELS" \| grep -q "boucle:human"; then$/ { p = 1 }
    p == 1 { print }
    p == 1 && /^  elif echo "\$LABELS" \| grep -q "boucle:working"/ { exit }
  ' lib/boucle-ci/dispatch.sh
}

@test "human note, no worker work: no MR, no branch, no state note → no work" {
  human_work_stubs_none
  run dispatch_human_note_work_exists 359
  assert_failure
}

@test "human note, no worker work: an open MR on the issue branch → work exists" {
  human_work_stubs_none
  forge_mr_lookup_by_branch() { [ "$2" = "opened" ] && echo 412 || echo ""; }
  run dispatch_human_note_work_exists 359
  assert_success
}

@test "human note, no worker work: a merged MR on the issue branch → work exists" {
  human_work_stubs_none
  forge_mr_lookup_by_branch() { [ "$2" = "merged" ] && echo 412 || echo ""; }
  run dispatch_human_note_work_exists 359
  assert_success
}

@test "human note, no worker work: a remote worker branch → work exists" {
  human_work_stubs_none
  forge_branch_list() { echo "boucle/359-mise-en-avant"; }
  run dispatch_human_note_work_exists 359
  assert_success
}

@test "human note, no worker work: a sibling branch number is NOT this issue's work" {
  human_work_stubs_none
  # boucle/35 is a prefix of boucle/359-…: a text prefix match must not
  # make another issue's branch count as work on #359.
  forge_branch_list() { printf '%s\n' "boucle/3590-other" "boucle/35-sibling"; }
  run dispatch_human_note_work_exists 359
  assert_failure
}

@test "human note, no worker work: a state note → work exists" {
  human_work_stubs_none
  forge_issue_notes() {
    echo '[{"id":1,"body":"intro\n<!-- boucle:state v=1 -->\n<details>","author":{"username":"up-bot"},"system":false}]'
  }
  run dispatch_human_note_work_exists 359
  assert_success
}

@test "human note, no worker work: a failing forge lookup → no work (triage, never the worker)" {
  human_work_stubs_none
  forge_mr_lookup_by_branch() { return 1; }
  forge_branch_list() { return 1; }
  forge_issue_notes() { return 1; }
  run dispatch_human_note_work_exists 359
  assert_failure
}

@test "human note, no worker work: the boucle:human branch routes to triage without work, worker with work" {
  block=$(extract_human_note_block)
  [ -n "$block" ] || { echo "boucle:human note block not found"; false; }
  echo "$block" | grep -q 'OBJECT_KIND" = "note"'
  echo "$block" | grep -q 'dispatch_human_actor; then'
  echo "$block" | grep -q 'dispatch_human_note_work_exists'
  echo "$block" | grep -q 'SHOULD_WORK=true'
  echo "$block" | grep -q 'SHOULD_TRIAGE=true'
}

@test "human note, no worker work: a bot-authored or non-note event on boucle:human still does nothing" {
  block=$(extract_human_note_block)
  # The only two flags in the block sit inside the human-note guard.
  flags=$(printf '%s\n' "$block" | grep -cE 'SHOULD_(WORK|TRIAGE)=true')
  guarded=$(printf '%s\n' "$block" | grep -cE '^\s+(SHOULD_(WORK|TRIAGE)=true|\s*if dispatch_human_note_work_exists)')
  [ "$flags" -eq 2 ]
  printf '%s\n' "$block" | grep -qE 'if \[ "\$OBJECT_KIND" = "note" \] && dispatch_human_actor; then'
}
