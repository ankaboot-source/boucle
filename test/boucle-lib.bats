#!/usr/bin/env bats
# test/boucle-lib.bats — tests for lib/boucle.sh shared helpers.
#
# Covers the cross-role invariants that were the root cause of the
# infinite-loop bugs (iteration forwarding, SHA matching) and the
# pure-function behavior of the extracted helpers.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
}

# ── Syntax ────────────────────────────────────────────────────────────

@test "lib/boucle.sh parses without syntax error" {
  run bash -n lib/boucle.sh
  assert_success
}

@test "lib/boucle.sh passes shfmt -d" {
  # Guard as test/command.bats and test/dispatch.bats already do: without it a
  # missing shfmt exits 127 and the test reports "lib/boucle.sh is not
  # formatted", which is a different — and false — claim.
  if ! command -v shfmt > /dev/null 2>&1; then skip "shfmt not installed"; fi
  run shfmt -d -i 2 -bn -ci -sr lib/boucle.sh
  assert_success
}

# ── Function definitions ───────────────────────────────────────────────

@test "defines set_boucle_label function" {
  run grep -E '^set_boucle_label\(\)' lib/boucle.sh
  assert_success
}

@test "defines resolve_reporter_id function" {
  run grep -E '^resolve_reporter_id\(\)' lib/boucle.sh
  assert_success
}

@test "defines get_work_item_global_id function" {
  run grep -E '^get_work_item_global_id\(\)' lib/boucle.sh
  assert_success
}

@test "defines get_work_item_children function" {
  run grep -E '^get_work_item_children\(\)' lib/boucle.sh
  assert_success
}

@test "defines close_issue function" {
  run grep -E '^close_issue\(\)' lib/boucle.sh
  assert_success
}

@test "defines maybe_close_parent function" {
  run grep -E '^maybe_close_parent\(\)' lib/boucle.sh
  assert_success
}

@test "defines preview_url_for_changed_files function" {
  run grep -E '^preview_url_for_changed_files\(\)' lib/boucle.sh
  assert_success
}

@test "defines chain_to_role function" {
  run grep -E '^chain_to_role\(\)' lib/boucle.sh
  assert_success
}

# ── chain_to_role: cross-role variable contract ───────────────────────
# These tests verify the invariants that were the root cause of the
# infinite-loop bugs. chain_to_role is the single contract point for
# forwarding state between roles; it must always forward BOUCLE_ISSUE
# and BOUCLE_ROLE, and must forward extra vars like BOUCLE_ITERATION.
#
# chain_to_role now delegates to forge_trigger_role (forge abstraction).
# We mock forge_trigger_role to capture its args, and mock forge_issue_get
# to prevent forge_init from sourcing the real backend.

# Helper: source lib/boucle.sh with mocked forge_* functions.
# Sets $CAPTURED_ARGS to the space-joined forge_trigger_role arguments.
source_with_mock_forge() {
  CAPTURED_ARGS=""
  export BOUCLE_FORGE_HOST="gitlab.example.com"
  export CI_PROJECT_ID="123"
  export BOUCLE_TRIGGER_TOKEN="tok123"
  # Mock forge_issue_get to prevent forge_init from sourcing the real backend
  forge_issue_get() { :; }
  # Mock forge_trigger_role: capture all args
  forge_trigger_role() { CAPTURED_ARGS="$*"; }
  source lib/boucle.sh
}

@test "chain_to_role always forwards BOUCLE_ISSUE" {
  source_with_mock_forge
  chain_to_role 42 worker
  [ -n "$CAPTURED_ARGS" ] || skip "forge_trigger_role not captured"
  # First arg is the issue IID
  local first="${CAPTURED_ARGS%% *}"
  [ "$first" = "42" ]
}

@test "chain_to_role forwards BOUCLE_ROLE when role is provided" {
  source_with_mock_forge
  chain_to_role 42 worker
  # Second arg is the role
  local second
  second=$(echo "$CAPTURED_ARGS" | awk '{print $2}')
  [ "$second" = "worker" ]
}

@test "chain_to_role does NOT forward BOUCLE_ROLE when role is empty" {
  source_with_mock_forge
  chain_to_role 42 ""
  # Second arg should be empty string
  local second
  second=$(echo "$CAPTURED_ARGS" | awk '{print $2}')
  [ -z "$second" ]
}

@test "chain_to_role forwards extra vars (BOUCLE_ITERATION)" {
  source_with_mock_forge
  chain_to_role 42 worker BOUCLE_ITERATION=2
  echo "$CAPTURED_ARGS" | grep -q 'BOUCLE_ITERATION=2'
}

@test "chain_to_role forwards multiple extra vars" {
  source_with_mock_forge
  chain_to_role 42 reviewer BOUCLE_ITERATION=3 BOUCLE_HEAD_SHA=abc1234
  echo "$CAPTURED_ARGS" | grep -q 'BOUCLE_ITERATION=3'
  echo "$CAPTURED_ARGS" | grep -q 'BOUCLE_HEAD_SHA=abc1234'
}

@test "chain_to_role delegates to forge_trigger_role" {
  source_with_mock_forge
  chain_to_role 42 worker
  # forge_trigger_role must have been called (CAPTURED_ARGS non-empty)
  [ -n "$CAPTURED_ARGS" ]
}

@test "chain_to_role passes issue_iid as first positional arg" {
  source_with_mock_forge
  chain_to_role 42 worker
  local first="${CAPTURED_ARGS%% *}"
  [ "$first" = "42" ]
}

@test "chain_to_role passes role as second positional arg" {
  source_with_mock_forge
  CI_DEFAULT_BRANCH=main chain_to_role 42 worker
  local second
  second=$(echo "$CAPTURED_ARGS" | awk '{print $2}')
  [ "$second" = "worker" ]
}

# ── preview_url_for_changed_files: route mapping ──────────────────────

@test "preview_url_for_changed_files returns empty for empty base_url" {
  # preview_url_for_changed_files uses global vars (base_url, changed, path)
  # so we source and call in a subshell with mocked git.
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    source lib/boucle.sh
    preview_url_for_changed_files ""
  '
  assert_success
  assert_output ""
}

@test "preview_url_for_changed_files returns base_url when no changed files" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    source lib/boucle.sh
    # Mock git diff to return empty
    git() { echo ""; }
    BRANCH=feature preview_url_for_changed_files "https://preview.example.com"
  '
  assert_success
  assert_output "https://preview.example.com"
}

@test "preview_url_for_changed_files maps src/pages/index.astro to root" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    source lib/boucle.sh
    git() { echo "src/pages/index.astro"; }
    BRANCH=feature preview_url_for_changed_files "https://preview.example.com"
  '
  assert_success
  assert_output "https://preview.example.com/"
}

@test "preview_url_for_changed_files maps src/pages/about.astro to /about" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    source lib/boucle.sh
    git() { echo "src/pages/about.astro"; }
    BRANCH=feature preview_url_for_changed_files "https://preview.example.com"
  '
  assert_success
  assert_output "https://preview.example.com/about"
}

@test "preview_url_for_changed_files maps nested src/pages/blog/post.astro to /blog/post" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    source lib/boucle.sh
    git() { echo "src/pages/blog/post.astro"; }
    BRANCH=feature preview_url_for_changed_files "https://preview.example.com"
  '
  assert_success
  assert_output "https://preview.example.com/blog/post"
}

@test "preview_url_for_changed_files falls back to parent for dynamic [slug].astro" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    source lib/boucle.sh
    git() { echo "src/pages/blog/[slug].astro"; }
    BRANCH=feature preview_url_for_changed_files "https://preview.example.com"
  '
  assert_success
  assert_output "https://preview.example.com/blog"
}

@test "preview_url_for_changed_files falls back to parent for [...slug].astro" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    source lib/boucle.sh
    git() { echo "src/pages/blog/[...slug].astro"; }
    BRANCH=feature preview_url_for_changed_files "https://preview.example.com"
  '
  assert_success
  assert_output "https://preview.example.com/blog"
}

# ── resolve_reporter_id: parent-chain walking ─────────────────────────
# Mock forge_issue_get to simulate bot-authored sub-issues with a human parent.
#
# Every test here pins BOUCLE_FORGE. resolve_reporter_id is forge-aware —
# it returns the numeric id on GitLab and the login on GitHub — so without
# the pin these assertions silently test whichever forge the environment
# happens to name. That is not hypothetical: the workflow exports
# BOUCLE_FORGE=github for every job, so unpinned they passed on a
# developer's machine (no variable → gitlab) and failed in CI.

@test "resolve_reporter_id returns author id when author is human" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    BOUCLE_BOT_USERNAME=up-bot BOUCLE_FORGE=gitlab
    # Mock forge_issue_get: return a human-authored issue
    forge_issue_get() {
      printf "%s" "{\"author\":{\"id\":999,\"username\":\"human\"}}"
    }
    source lib/boucle.sh
    result=$(resolve_reporter_id 42)
    [ "$result" = "999" ]
  '
  assert_success
}

@test "resolve_reporter_id walks up to parent when author is bot" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    BOUCLE_BOT_USERNAME=up-bot BOUCLE_FORGE=gitlab
    # Mock forge_issue_get: return different data based on IID
    forge_issue_get() {
      case "$1" in
        42)
          printf "%s" "{\"author\":{\"id\":1,\"username\":\"up-bot\"},\"description\":\"## Parent issue\n\n#10\"}"
          ;;
        10)
          printf "%s" "{\"author\":{\"id\":777,\"username\":\"human\"}}"
          ;;
        *) printf "%s" "{}" ;;
      esac
    }
    source lib/boucle.sh
    result=$(resolve_reporter_id 42)
    [ "$result" = "777" ]
  '
  assert_success
}

@test "resolve_reporter_id returns bot id when no parent found" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    BOUCLE_BOT_USERNAME=up-bot BOUCLE_FORGE=gitlab
    # Mock forge_issue_get: bot-authored issue with no parent link
    forge_issue_get() {
      printf "%s" "{\"author\":{\"id\":1,\"username\":\"up-bot\"},\"description\":\"No parent here\"}"
    }
    source lib/boucle.sh
    result=$(resolve_reporter_id 42)
    [ "$result" = "1" ]
  '
  assert_success
}

@test "resolve_reporter_id follows e2e-origin marker when bot follow-up has no parent" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    BOUCLE_BOT_USERNAME=up-bot BOUCLE_FORGE=gitlab
    # Mock forge_issue_get: an E2E-fail follow-up (bot-authored, no parent
    # section, but with the qualified origin marker pointing to the
    # original issue whose author is the human).
    forge_issue_get() {
      case "$1" in
        42)
          printf "%s" "{\"author\":{\"id\":1,\"username\":\"up-bot\"},\"description\":\"E2E verification failed for issue #49.\n\n## Origin — E2E regression\n<!-- boucle:e2e-origin v=1 iid=49 -->\nFollow-up of #49: production E2E verification failed after its MR was merged (see Trace below). This is a qualified follow-up link — NOT a parent/child relationship.\n\n## Trace\n...\"}"
          ;;
        49)
          printf "%s" "{\"author\":{\"id\":999,\"username\":\"human\"}}"
          ;;
        *) printf "%s" "{}" ;;
      esac
    }
    source lib/boucle.sh
    result=$(resolve_reporter_id 42)
    [ "$result" = "999" ]
  '
  assert_success
}

@test "resolve_reporter_id prefers parent chain over e2e-origin marker" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    BOUCLE_BOT_USERNAME=up-bot BOUCLE_FORGE=gitlab
    # Mock forge_issue_get: bot-authored issue carrying BOTH a parent
    # section and an e2e-origin marker — the parent chain must win
    # (the origin marker is only a fallback when no parent exists).
    forge_issue_get() {
      case "$1" in
        42)
          printf "%s" "{\"author\":{\"id\":1,\"username\":\"up-bot\"},\"description\":\"## Parent issue\n\n#10\n\n## Origin — E2E regression\n<!-- boucle:e2e-origin v=1 iid=49 -->\"}"
          ;;
        10)
          printf "%s" "{\"author\":{\"id\":777,\"username\":\"human\"}}"
          ;;
        *) printf "%s" "{}" ;;
      esac
    }
    source lib/boucle.sh
    result=$(resolve_reporter_id 42)
    [ "$result" = "777" ]
  '
  assert_success
}

@test "resolve_reporter_id falls back to prose line for legacy e2e follow-ups" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    BOUCLE_BOT_USERNAME=up-bot BOUCLE_FORGE=gitlab
    # Mock forge_issue_get: legacy bot-authored follow-up created BEFORE the
    # origin marker existed — only the prose intro line references the
    # original issue; that original issue is human-authored.
    forge_issue_get() {
      case "$1" in
        42)
          printf "%s" "{\"author\":{\"id\":1,\"username\":\"up-bot\"},\"description\":\"E2E verification failed for issue #49.\n\n## Trace\n<!-- boucle:verdict v=1 role=e2e sha=abc -->\nVERDICT: FAIL\n...\"}"
          ;;
        49)
          printf "%s" "{\"author\":{\"id\":999,\"username\":\"human\"}}"
          ;;
        *) printf "%s" "{}" ;;
      esac
    }
    source lib/boucle.sh
    result=$(resolve_reporter_id 42)
    [ "$result" = "999" ]
  '
  assert_success
}

@test "resolve_reporter_id walks the full chain on legacy e2e follow-ups of follow-ups" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    BOUCLE_BOT_USERNAME=up-bot BOUCLE_FORGE=gitlab
    # Mock forge_issue_get: follow-up of a follow-up, all bot-authored and
    # legacy (prose line only) — the walk must land on the ORIGINAL human
    # reporter (issue 42 -> 67 -> 49 -> human 999).
    forge_issue_get() {
      case "$1" in
        42)
          printf "%s" "{\"author\":{\"id\":1,\"username\":\"up-bot\"},\"description\":\"E2E verification failed for issue #67.\n\n## Trace\n...\"}"
          ;;
        67)
          printf "%s" "{\"author\":{\"id\":2,\"username\":\"up-bot\"},\"description\":\"E2E verification failed for issue #49.\n\n## Trace\n...\"}"
          ;;
        49)
          printf "%s" "{\"author\":{\"id\":999,\"username\":\"human\"}}"
          ;;
        *) printf "%s" "{}" ;;
      esac
    }
    source lib/boucle.sh
    result=$(resolve_reporter_id 42)
    [ "$result" = "999" ]
  '
  assert_success
}

@test "resolve_reporter_id walks multiple levels up parent chain" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    BOUCLE_BOT_USERNAME=up-bot BOUCLE_FORGE=gitlab
    # Mock forge_issue_get: walk up multiple parent levels
    forge_issue_get() {
      case "$1" in
        42)
          printf "%s" "{\"author\":{\"id\":1,\"username\":\"up-bot\"},\"description\":\"## Parent issue\n\n#52\"}"
          ;;
        52)
          printf "%s" "{\"author\":{\"id\":2,\"username\":\"up-bot\"},\"description\":\"## Parent issue\n\n#55\"}"
          ;;
        55)
          printf "%s" "{\"author\":{\"id\":888,\"username\":\"human\"}}"
          ;;
        *) printf "%s" "{}" ;;
      esac
    }
    source lib/boucle.sh
    result=$(resolve_reporter_id 42)
    [ "$result" = "888" ]
  '
  assert_success
}

# ── resolve_reporter_id: forge-appropriate assignment identifier ────────
# GitHub's assignees[] API rejects numeric user IDs (silent no-op) and
# requires the login. BOUCLE_BOT_ID is already documented as "login on
# GitHub, numeric on GitLab" (bin/forge/common.sh:34); the reporter-id
# resolver follows the same convention so its sole consumers
# (forge_issue_assign / forge_mr_assign) receive a value the forge
# accepts. Regression: a PR on a consumer was never assigned to the
# human after a reviewer PASS because the numeric author.id was sent to
# assignees[] and silently dropped.

@test "resolve_reporter_id returns login on GitHub (assignees[] needs a username)" {
  run bash -c '
    BOUCLE_FORGE=github BOUCLE_FORGE_HOST=github.com CI_PROJECT_ID=1
    BOUCLE_BOT_USERNAME=up-bot
    forge_issue_get() {
      printf "%s" "{\"author\":{\"id\":999,\"username\":\"alice\"}}"
    }
    source lib/boucle.sh
    result=$(resolve_reporter_id 42)
    [ "$result" = "alice" ]
  '
  assert_success
}

@test "resolve_reporter_id still returns numeric id on GitLab (assignee_ids[])" {
  run bash -c '
    BOUCLE_FORGE=gitlab BOUCLE_FORGE_HOST=gitlab.example.com CI_PROJECT_ID=1
    BOUCLE_BOT_USERNAME=up-bot BOUCLE_FORGE=gitlab
    forge_issue_get() {
      printf "%s" "{\"author\":{\"id\":999,\"username\":\"alice\"}}"
    }
    source lib/boucle.sh
    result=$(resolve_reporter_id 42)
    [ "$result" = "999" ]
  '
  assert_success
}

# ── resolve_reporter_username: parent-chain walking (allow-list gate) ──
# Same walk semantics as resolve_reporter_id, but returns the username of
# the resolved human reporter. Used by check_allow_list_gate.

@test "resolve_reporter_username returns author username when author is human" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    BOUCLE_BOT_USERNAME=up-bot BOUCLE_FORGE=gitlab
    forge_issue_get() {
      printf "%s" "{\"author\":{\"id\":999,\"username\":\"alice\"}}"
    }
    source lib/boucle.sh
    result=$(resolve_reporter_username 42)
    [ "$result" = "alice" ]
  '
  assert_success
}

@test "resolve_reporter_username walks up to parent when author is bot" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    BOUCLE_BOT_USERNAME=up-bot BOUCLE_FORGE=gitlab
    forge_issue_get() {
      case "$1" in
        42)
          printf "%s" "{\"author\":{\"id\":1,\"username\":\"up-bot\"},\"description\":\"## Parent issue\n\n#10\"}"
          ;;
        10)
          printf "%s" "{\"author\":{\"id\":777,\"username\":\"bob\"}}"
          ;;
        *) printf "%s" "{}" ;;
      esac
    }
    source lib/boucle.sh
    result=$(resolve_reporter_username 42)
    [ "$result" = "bob" ]
  '
  assert_success
}

@test "resolve_reporter_username returns empty on API failure" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    BOUCLE_BOT_USERNAME=up-bot BOUCLE_FORGE=gitlab
    forge_issue_get() { return 1; }
    source lib/boucle.sh
    result=$(resolve_reporter_username 42)
    [ -z "$result" ]
  '
  assert_success
}

@test "defines resolve_reporter_username function" {
  run grep -E '^resolve_reporter_username\(\)' lib/boucle.sh
  assert_success
}

# ── get_work_item_children: array validation ──────────────────────────

@test "get_work_item_children returns empty array on API failure" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    # Mock forge_issue_get to prevent forge_init
    forge_issue_get() { :; }
    # Mock forge_work_item_children: return empty array on failure
    forge_work_item_children() { echo "[]"; }
    source lib/boucle.sh
    result=$(get_work_item_children 42)
    [ "$result" = "[]" ]
  '
  assert_success
}

@test "get_work_item_children passes through forge_work_item_children output" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    # Mock forge_issue_get to prevent forge_init
    forge_issue_get() { :; }
    # Mock forge_work_item_children: return an error object (pass-through)
    forge_work_item_children() { printf "%s" "{\"message\":\"403 Forbidden\"}"; }
    source lib/boucle.sh
    result=$(get_work_item_children 42)
    # get_work_item_children is a thin wrapper; passes through forge output
    echo "$result" | grep -q "403 Forbidden"
  '
  assert_success
}

@test "get_work_item_children passes through genuine array" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    # Mock forge_issue_get to prevent forge_init
    forge_issue_get() { :; }
    # Mock forge_work_item_children: return genuine array
    forge_work_item_children() { printf "%s" "[{\"iid\":1,\"state\":\"opened\"},{\"iid\":2,\"state\":\"closed\"}]"; }
    source lib/boucle.sh
    result=$(get_work_item_children 42)
    echo "$result" | grep -q "iid.*1"
    echo "$result" | grep -q "iid.*2"
  '
  assert_success
}

# ── get_work_item_global_id ───────────────────────────────────────────

@test "get_work_item_global_id returns id from valid work item" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    # Mock forge_issue_get to prevent forge_init
    forge_issue_get() { :; }
    # Mock forge_work_item_global_id: return a global ID
    forge_work_item_global_id() { printf "%s" "gid://gitlab/WorkItem/123"; }
    source lib/boucle.sh
    result=$(get_work_item_global_id 42)
    [ "$result" = "gid://gitlab/WorkItem/123" ]
  '
  assert_success
}

@test "get_work_item_global_id returns empty on API failure" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    source lib/boucle.sh
    glab() { return 1; }
    result=$(get_work_item_global_id 42)
    [ "$result" = "" ]
  '
  assert_success
}

@test "get_work_item_global_id returns empty for 403 error object" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    source lib/boucle.sh
    glab() { printf "%s" "{\"message\":\"403 Forbidden\"}"; }
    result=$(get_work_item_global_id 42)
    [ "$result" = "" ]
  '
  assert_success
}

# ── close_issue ───────────────────────────────────────────────────────

@test "close_issue calls forge_issue_close with the issue IID" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    # Mock forge_issue_get to prevent forge_init
    forge_issue_get() { :; }
    # Mock forge_issue_close: capture the IID
    CLOSED=""
    forge_issue_close() { CLOSED="$1"; }
    source lib/boucle.sh
    close_issue 42
    [ "$CLOSED" = "42" ]
  '
  assert_success
}

# ── New deploy/review mode helpers ────────────────────────────────────

@test "defines boucle_deploy_mode function" {
  run grep -E '^boucle_deploy_mode\(\)' lib/boucle.sh
  assert_success
}

@test "defines boucle_review_mode function" {
  run grep -E '^boucle_review_mode\(\)' lib/boucle.sh
  assert_success
}

@test "defines boucle_is_self_deploy function" {
  run grep -E '^boucle_is_self_deploy\(\)' lib/boucle.sh
  assert_success
}

@test "defines boucle_is_external_deploy function" {
  run grep -E '^boucle_is_external_deploy\(\)' lib/boucle.sh
  assert_success
}

@test "defines boucle_is_preview_review function" {
  run grep -E '^boucle_is_preview_review\(\)' lib/boucle.sh
  assert_success
}

@test "defines boucle_is_diff_review function" {
  run grep -E '^boucle_is_diff_review\(\)' lib/boucle.sh
  assert_success
}

@test "defines boucle_resolve_live_url function" {
  run grep -E '^boucle_resolve_live_url\(\)' lib/boucle.sh
  assert_success
}

@test "defines boucle_worker_should_deploy function" {
  run grep -E '^boucle_worker_should_deploy\(\)' lib/boucle.sh
  assert_success
}

@test "boucle_deploy_mode defaults to self" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_DEPLOY_MODE=""
    source lib/boucle.sh
    boucle_deploy_mode
  '
  assert_success
  assert_output "self"
}

@test "boucle_deploy_mode returns external when set" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_DEPLOY_MODE=external
    source lib/boucle.sh
    boucle_deploy_mode
  '
  assert_success
  assert_output "external"
}

@test "boucle_review_mode defaults to preview" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_REVIEW_MODE=""
    source lib/boucle.sh
    boucle_review_mode
  '
  assert_success
  assert_output "preview"
}

@test "boucle_review_mode returns diff when set" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_REVIEW_MODE=diff
    source lib/boucle.sh
    boucle_review_mode
  '
  assert_success
  assert_output "diff"
}

@test "boucle_is_self_deploy returns 0 for default self mode" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_DEPLOY_MODE=""
    source lib/boucle.sh
    boucle_is_self_deploy && echo "OK" || echo "FAIL"
  '
  assert_success
  assert_output "OK"
}

@test "boucle_is_external_deploy returns 0 for external mode" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_DEPLOY_MODE=external
    source lib/boucle.sh
    boucle_is_external_deploy && echo "OK" || echo "FAIL"
  '
  assert_success
  assert_output "OK"
}

@test "boucle_is_diff_review returns 0 for diff mode" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_REVIEW_MODE=diff
    source lib/boucle.sh
    boucle_is_diff_review && echo "OK" || echo "FAIL"
  '
  assert_success
  assert_output "OK"
}

@test "boucle_worker_should_deploy returns 0 in default self+preview mode" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_DEPLOY_MODE=""
    BOUCLE_REVIEW_MODE=""
    BOUCLE_DEPLOY_CMD="npx --yes wrangler pages deploy public"
    source lib/boucle.sh
    boucle_worker_should_deploy && echo "OK" || echo "FAIL"
  '
  assert_success
  assert_output "OK"
}

@test "boucle_worker_should_deploy returns 1 in external mode" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_DEPLOY_MODE=external
    BOUCLE_REVIEW_MODE=preview
    source lib/boucle.sh
    boucle_worker_should_deploy && echo "OK" || echo "FAIL"
  '
  assert_success
  assert_output "FAIL"
}

@test "boucle_worker_should_deploy returns 1 in diff review mode" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_DEPLOY_MODE=self
    BOUCLE_REVIEW_MODE=diff
    source lib/boucle.sh
    boucle_worker_should_deploy && echo "OK" || echo "FAIL"
  '
  assert_success
  assert_output "FAIL"
}

@test "boucle_worker_should_deploy returns 1 when BOUCLE_DEPLOY_CMD empty (GitLab Pages mode)" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_DEPLOY_MODE=self
    BOUCLE_REVIEW_MODE=preview
    BOUCLE_DEPLOY_CMD=""
    source lib/boucle.sh
    boucle_worker_should_deploy && echo "OK" || echo "FAIL"
  '
  assert_success
  assert_output "FAIL"
}

# ── boucle_is_screenshot_review_effective (auto-fallback) ──────────────
# Screenshot mode is "effective" when explicitly requested OR when preview
# mode (the default) is used with a deploy provider that has no per-branch
# preview (github-pages, gitlab-pages). In the auto-fallback case, the
# worker captures screenshots locally instead of overwriting production,
# and the reviewer grades from those screenshots instead of degrading to
# blind diff review.

@test "defines boucle_is_screenshot_review_effective function" {
  run grep -E '^boucle_is_screenshot_review_effective\(\)' lib/boucle.sh
  assert_success
}

@test "boucle_is_screenshot_review_effective returns true for explicit screenshot mode" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_REVIEW_MODE=screenshot
    source lib/boucle.sh
    boucle_is_screenshot_review_effective && echo "TRUE" || echo "FALSE"
  '
  assert_success
  assert_output "TRUE"
}

@test "boucle_is_screenshot_review_effective returns true for preview + github-pages (auto-fallback)" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_REVIEW_MODE=preview
    BOUCLE_DEPLOY_PROVIDER=github-pages
    source lib/boucle.sh
    boucle_is_screenshot_review_effective && echo "TRUE" || echo "FALSE"
  '
  assert_success
  assert_output "TRUE"
}

@test "boucle_is_screenshot_review_effective returns true for preview + gitlab-pages (auto-fallback)" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_REVIEW_MODE=preview
    BOUCLE_DEPLOY_PROVIDER=gitlab-pages
    source lib/boucle.sh
    boucle_is_screenshot_review_effective && echo "TRUE" || echo "FALSE"
  '
  assert_success
  assert_output "TRUE"
}

@test "boucle_is_screenshot_review_effective returns false for preview + no provider (self mode has per-branch preview)" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_REVIEW_MODE=preview
    BOUCLE_DEPLOY_PROVIDER=""
    source lib/boucle.sh
    boucle_is_screenshot_review_effective && echo "TRUE" || echo "FALSE"
  '
  assert_success
  assert_output "FALSE"
}

@test "boucle_is_screenshot_review_effective returns false for diff mode + github-pages" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_REVIEW_MODE=diff
    BOUCLE_DEPLOY_PROVIDER=github-pages
    source lib/boucle.sh
    boucle_is_screenshot_review_effective && echo "TRUE" || echo "FALSE"
  '
  assert_success
  assert_output "FALSE"
}

@test "boucle_is_screenshot_review_effective returns false for default mode + no provider" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_REVIEW_MODE=""
    BOUCLE_DEPLOY_PROVIDER=""
    source lib/boucle.sh
    boucle_is_screenshot_review_effective && echo "TRUE" || echo "FALSE"
  '
  assert_success
  assert_output "FALSE"
}

# ── boucle_worker_should_deploy auto-fallback ──────────────────────────

@test "boucle_worker_should_deploy returns 1 for preview + github-pages (auto-screenshot, no production clobber)" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_DEPLOY_MODE=self
    BOUCLE_REVIEW_MODE=preview
    BOUCLE_DEPLOY_PROVIDER=github-pages
    source lib/boucle.sh
    boucle_worker_should_deploy && echo "OK" || echo "FAIL"
  '
  assert_success
  assert_output "FAIL"
}

@test "boucle_worker_should_deploy returns 1 for screenshot + github-pages (explicit screenshot, no push)" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_DEPLOY_MODE=self
    BOUCLE_REVIEW_MODE=screenshot
    BOUCLE_DEPLOY_PROVIDER=github-pages
    source lib/boucle.sh
    boucle_worker_should_deploy && echo "OK" || echo "FAIL"
  '
  assert_success
  assert_output "FAIL"
}

@test "boucle_worker_should_deploy returns 1 for screenshot + no provider (explicit screenshot, no deploy)" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_DEPLOY_MODE=self
    BOUCLE_REVIEW_MODE=screenshot
    BOUCLE_DEPLOY_CMD="npx --yes wrangler pages deploy public"
    source lib/boucle.sh
    boucle_worker_should_deploy && echo "OK" || echo "FAIL"
  '
  assert_success
  assert_output "FAIL"
}

@test "boucle_worker_should_deploy returns 1 for preview + gitlab-pages (auto-screenshot)" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_DEPLOY_MODE=self
    BOUCLE_REVIEW_MODE=preview
    BOUCLE_DEPLOY_PROVIDER=gitlab-pages
    BOUCLE_DEPLOY_CMD=""
    source lib/boucle.sh
    boucle_worker_should_deploy && echo "OK" || echo "FAIL"
  '
  assert_success
  assert_output "FAIL"
}

@test "boucle_resolve_live_url returns CI_PAGES_URL in gitlab-pages provider mode" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_LIVE_URL=""
    BOUCLE_PRODUCTION_URL=""
    BOUCLE_DEPLOY_PROVIDER=gitlab-pages
    CI_PAGES_URL="https://user.example.gitlab.io/project"
    source lib/boucle.sh
    boucle_resolve_live_url ""
  '
  assert_success
  assert_output "https://user.example.gitlab.io/project"
}

@test "boucle_resolve_live_url does not use CI_PAGES_URL without gitlab-pages provider" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_LIVE_URL=""
    BOUCLE_PRODUCTION_URL=""
    BOUCLE_DEPLOY_PROVIDER=""
    BOUCLE_DEPLOY_MODE=self
    BOUCLE_DEPLOY_PROJECT=""
    CI_PAGES_URL="https://user.example.gitlab.io/project"
    source lib/boucle.sh
    boucle_resolve_live_url ""
  '
  assert_success
  assert_output ""
}

@test "boucle_resolve_live_url returns BOUCLE_LIVE_URL when set" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_LIVE_URL="https://example.com"
    BOUCLE_PRODUCTION_URL=""
    BOUCLE_DEPLOY_PROJECT=""
    source lib/boucle.sh
    boucle_resolve_live_url ""
  '
  assert_success
  assert_output "https://example.com"
}

@test "boucle_resolve_live_url falls back to BOUCLE_PRODUCTION_URL" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_LIVE_URL=""
    BOUCLE_PRODUCTION_URL="https://prod.example.com"
    source lib/boucle.sh
    boucle_resolve_live_url ""
  '
  assert_success
  assert_output "https://prod.example.com"
}

@test "boucle_resolve_live_url returns pages.dev fallback in self mode" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_DEPLOY_MODE=self
    BOUCLE_LIVE_URL=""
    BOUCLE_PRODUCTION_URL=""
    BOUCLE_DEPLOY_PROJECT="my-site"
    source lib/boucle.sh
    boucle_resolve_live_url ""
  '
  assert_success
  assert_output "https://my-site.pages.dev"
}

@test "boucle_resolve_live_url returns empty in external mode without BOUCLE_LIVE_URL" {
  run bash -c '
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    forge_issue_get() { :; }
    forge_issue_labels_get() { echo ""; }
    forge_issue_labels_set() { :; }
    BOUCLE_DEPLOY_MODE=external
    BOUCLE_LIVE_URL=""
    BOUCLE_PRODUCTION_URL=""
    source lib/boucle.sh
    boucle_resolve_live_url ""
  '
  assert_success
  assert_output ""
}

# ── Regression: check-suite vocabulary mapping and pending detection ────

@test "gitlab forge_commit_check_suites maps pending→queued status" {
  run bash -c '
    BOUCLE_FORGE_HOST=gitlab.example.com BOUCLE_PROJECT_ID=1
    # Mock glab to return a pending GitLab status
    glab() {
      printf '"'"'[{"name":"test","status":"pending","ref":"main"}]'"'"'
    }
    # Source the forge file directly (not forge_init which needs common.sh)
    source bin/forge/gitlab.sh
    result=$(forge_commit_check_suites abc123)
    echo "$result" | jq -e ".[0].status == \"queued\"" > /dev/null
  '
  assert_success
}

@test "gitlab forge_commit_check_suites maps running→in_progress status" {
  run bash -c '
    BOUCLE_FORGE_HOST=gitlab.example.com BOUCLE_PROJECT_ID=1
    glab() {
      printf '"'"'[{"name":"test","status":"running","ref":"main"}]'"'"'
    }
    source bin/forge/gitlab.sh
    result=$(forge_commit_check_suites abc123)
    echo "$result" | jq -e ".[0].status == \"in_progress\"" > /dev/null
  '
  assert_success
}

@test "gitlab forge_commit_check_suites maps canceled→cancelled conclusion" {
  run bash -c '
    BOUCLE_FORGE_HOST=gitlab.example.com BOUCLE_PROJECT_ID=1
    glab() {
      printf '"'"'[{"name":"test","status":"canceled","ref":"main"}]'"'"'
    }
    source bin/forge/gitlab.sh
    result=$(forge_commit_check_suites abc123)
    echo "$result" | jq -e ".[0].conclusion == \"cancelled\"" > /dev/null
  '
  assert_success
}

@test "gitlab forge_commit_check_suites maps success→success conclusion" {
  run bash -c '
    BOUCLE_FORGE_HOST=gitlab.example.com BOUCLE_PROJECT_ID=1
    glab() {
      printf '"'"'[{"name":"test","status":"success","ref":"main"}]'"'"'
    }
    source bin/forge/gitlab.sh
    result=$(forge_commit_check_suites abc123)
    echo "$result" | jq -e ".[0].conclusion == \"success\"" > /dev/null
  '
  assert_success
}

@test "gitlab forge_commit_check_suites maps failed→failure conclusion" {
  run bash -c '
    BOUCLE_FORGE_HOST=gitlab.example.com BOUCLE_PROJECT_ID=1
    glab() {
      printf '"'"'[{"name":"test","status":"failed","ref":"main"}]'"'"'
    }
    source bin/forge/gitlab.sh
    result=$(forge_commit_check_suites abc123)
    echo "$result" | jq -e ".[0].conclusion == \"failure\"" > /dev/null
  '
  assert_success
}

@test "pending-query is vocabulary-agnostic: treats running conclusion as pending" {
  run bash -c '
    # Mock data with GitHub-style and GitLab-style mixed
    data='"'"'[{"name":"a","status":"completed","conclusion":"running"},{"name":"b","status":"completed","conclusion":"success"}]'"'"'
    count=$(echo "$data" | jq -r '"'"'
      def is_pending: . == "queued" or . == "in_progress" or . == "pending" or . == "running";
      [.[] | select(.conclusion == null or (.conclusion | is_pending) or (.status | is_pending))]
      | length
    '"'"')
    [ "$count" -eq 1 ]
  '
  assert_success
}

@test "pending-query is vocabulary-agnostic: treats pending status as pending" {
  run bash -c '
    data='"'"'[{"name":"a","status":"pending","conclusion":null},{"name":"b","status":"completed","conclusion":"success"}]'"'"'
    count=$(echo "$data" | jq -r '"'"'
      def is_pending: . == "queued" or . == "in_progress" or . == "pending" or . == "running";
      [.[] | select(.conclusion == null or (.conclusion | is_pending) or (.status | is_pending))]
      | length
    '"'"')
    [ "$count" -eq 1 ]
  '
  assert_success
}

@test "failure-detection query returns true on failure conclusion" {
  run bash -c '
    data='"'"'[{"name":"a","conclusion":"success"},{"name":"b","conclusion":"failure"},{"name":"c","conclusion":"cancelled"}]'"'"'
    count=$(echo "$data" | jq -r '"'"'[.[] | select(.conclusion == "failure" or .conclusion == "cancelled" or .conclusion == "timed_out" or .conclusion == "action_required")] | length'"'"')
    [ "$count" -eq 2 ]
  '
  assert_success
}

@test "failure-detection query returns false on all success" {
  run bash -c '
    data='"'"'[{"name":"a","conclusion":"success"},{"name":"b","conclusion":"success"}]'"'"'
    count=$(echo "$data" | jq -r '"'"'[.[] | select(.conclusion == "failure" or .conclusion == "cancelled" or .conclusion == "timed_out" or .conclusion == "action_required")] | length'"'"')
    [ "$count" -eq 0 ]
  '
  assert_success
}

@test "post-merge external timeout exits 1 when suites never conclude" {
  # Write a helper script to avoid nested quoting
  local helper_script
  helper_script=$(mktemp)
  cat > "$helper_script" << 'HELPER'
#!/usr/bin/env bash
BOUCLE_ISSUE=42
BOUCLE_LIVE_URL="https://example.com"
forge_commit_check_suites() {
  echo '[{"name":"test","status":"in_progress","conclusion":null}]'
}
forge_issue_note() { :; }
BOUCLE_FORGE_HOST=github.com
BOUCLE_PROJECT_ID=1
forge_issue_get() { :; }
forge_issue_labels_get() { echo ""; }
forge_issue_labels_set() { :; }
export BOUCLE_DEPLOY_MODE=external
export BOUCLE_EXTERNAL_DEPLOY_WAIT=20
source lib/boucle.sh
head_sha="abc123"
wait_sec="${BOUCLE_EXTERNAL_DEPLOY_WAIT:-600}"
wait_sec=$(echo "$wait_sec" | tr -cd '0-9')
[ -z "$wait_sec" ] || [ "$wait_sec" -eq 0 ] 2>/dev/null && wait_sec=600
max_attempts=$((wait_sec / 10))
[ "$max_attempts" -lt 1 ] && max_attempts=1
attempt=0
all_done=true
while [ "$attempt" -lt "$max_attempts" ]; do
  attempt=$((attempt + 1))
  check_data=$(forge_commit_check_suites "$head_sha")
  pending_count=$(echo "$check_data" | jq -r '
    def is_pending: . == "queued" or . == "in_progress" or . == "pending" or . == "running";
    [.[] | select(.conclusion == null or (.conclusion | is_pending) or (.status | is_pending))]
    | length' 2>/dev/null || echo 1)
  if [ "$pending_count" -eq 0 ]; then
    all_done=true
    break
  fi
  if [ "$attempt" -ge "$max_attempts" ]; then
    all_done=false
    break
  fi
  sleep 1
done
if [ "$all_done" != "true" ]; then
  echo "TIMEOUT_REACHED"
  exit 1
fi
echo "SUCCESS"
HELPER
  chmod +x "$helper_script"
  run "$helper_script"
  rm -f "$helper_script"
  assert_failure
  assert_output --partial "TIMEOUT_REACHED"
}

@test "post-merge external failure detection exits 1 when suites fail" {
  local helper_script
  helper_script=$(mktemp)
  cat > "$helper_script" << 'HELPER'
#!/usr/bin/env bash
BOUCLE_ISSUE=42
BOUCLE_LIVE_URL="https://example.com"
forge_commit_check_suites() {
  echo '[{"name":"test","status":"completed","conclusion":"failure"}]'
}
forge_issue_note() { :; }
check_data=$(forge_commit_check_suites "abc123")
failed_count=$(echo "$check_data" | jq -r '[.[] | select(.conclusion == "failure" or .conclusion == "cancelled" or .conclusion == "timed_out" or .conclusion == "action_required")] | length')
if [ "$failed_count" -gt 0 ]; then
  echo "FAILURE_DETECTED"
  exit 1
fi
echo "SUCCESS"
HELPER
  chmod +x "$helper_script"
  run "$helper_script"
  rm -f "$helper_script"
  assert_failure
  assert_output --partial "FAILURE_DETECTED"
}

@test "post-merge self mode calls boucle_do_deploy and chains to e2e with the URL" {
  # The push of the merge commit starts no deploy job (every loop job requires
  # a trigger pipeline). Post-merge self mode must build + deploy directly via
  # boucle_do_deploy (NOT poll for a pipeline) and chain to e2e with the URL.
  local helper_script
  helper_script=$(mktemp)
  cat > "$helper_script" << 'HELPER'
#!/usr/bin/env bash
BOUCLE_ISSUE=42
# Explicit: the CI job inherits BOUCLE_DEPLOY_MODE from the workflow env, and
# this test asserts the SELF path (it is in the name). Relying on the code
# default made it pass locally and fail on the runner.
BOUCLE_DEPLOY_MODE=self
BOUCLE_DEPLOY_CMD="echo DEPLOYED https://example.com"
BOUCLE_DEPLOY_URL_REGEX="https://[a-zA-Z0-9./-]+"
BOUCLE_BUILD_CMD="echo BUILD_RAN"
BOUCLE_BUILD_OUTPUT=""
BOUCLE_DEFAULT_BRANCH=main
BOUCLE_FORGE_HOST=github.com
BOUCLE_PROJECT_ID=1
forge_issue_get() { :; }
forge_issue_labels_get() { echo ""; }
forge_issue_labels_set() { :; }
forge_trigger_role() { echo "TRIGGERED:$1:$2:$3"; }
curl() { echo "200"; }
source lib/boucle.sh
source lib/boucle-ci/post-merge.sh
boucle_ci_post_merge
HELPER
  chmod +x "$helper_script"
  run "$helper_script"
  rm -f "$helper_script"
  assert_success
  assert_output --partial "TRIGGERED:42:e2e:BOUCLE_LIVE_URL=https://example.com"
  refute_output --partial "waiting for deploy pipeline"
  refute_output --partial "forge_pipeline_status_for_ref"
}

@test "post-merge self mode exits 1 when boucle_do_deploy fails" {
  local helper_script
  helper_script=$(mktemp)
  cat > "$helper_script" << 'HELPER'
#!/usr/bin/env bash
BOUCLE_ISSUE=42
# Explicit: the CI job inherits BOUCLE_DEPLOY_MODE from the workflow env, and
# this test asserts the SELF path (it is in the name). Relying on the code
# default made it pass locally and fail on the runner.
BOUCLE_DEPLOY_MODE=self
BOUCLE_DEPLOY_CMD="echo FAILED; exit 1"
BOUCLE_DEPLOY_URL_REGEX="https://[a-zA-Z0-9./-]+"
BOUCLE_BUILD_CMD="echo BUILD_RAN"
BOUCLE_BUILD_OUTPUT=""
BOUCLE_DEFAULT_BRANCH=main
BOUCLE_FORGE_HOST=github.com
BOUCLE_PROJECT_ID=1
forge_issue_get() { :; }
forge_issue_labels_get() { echo ""; }
forge_issue_labels_set() { :; }
forge_trigger_role() { echo "TRIGGERED:$1:$2:$3"; }
source lib/boucle.sh
source lib/boucle-ci/post-merge.sh
boucle_ci_post_merge
HELPER
  chmod +x "$helper_script"
  run "$helper_script"
  rm -f "$helper_script"
  assert_failure
  assert_output --partial "FAIL: deploy failed in post-merge self mode"
}

@test "boucle_do_deploy exposes job-local BRANCH to the deploy command" {
  # Regression (observed on a consumer, 2026-08): the deploy consolidation into
  # boucle_do_deploy dropped the job-local BRANCH assignment that the
  # documented $$BRANCH contract relies on (.gitlab-ci.yml deploy templates:
  # wrangler/netlify/rsync use $$BRANCH). Under the CI job's set -u, any
  # BOUCLE_DEPLOY_CMD referencing $$BRANCH died with "BRANCH: unbound
  # variable" — every post-merge deploy failed and production stopped
  # redeploying. The eval must see BRANCH=$BOUCLE_DEFAULT_BRANCH.
  local helper_script='$0'
  helper_script=$(mktemp)
  cat > "$helper_script" << 'HELPER'
#!/usr/bin/env bash
set -u
BOUCLE_DEPLOY_MODE=self
BOUCLE_DEPLOY_CMD='echo "DEPLOYED https://cdn.example.com/$BRANCH"'
BOUCLE_DEPLOY_URL_REGEX="https://[a-zA-Z0-9./-]+"
BOUCLE_BUILD_CMD="echo BUILD_RAN"
BOUCLE_BUILD_OUTPUT=""
BOUCLE_DEFAULT_BRANCH=master
BOUCLE_FORGE_HOST=github.com
BOUCLE_PROJECT_ID=1
forge_issue_get() { :; }
forge_issue_labels_get() { echo ""; }
forge_issue_labels_set() { :; }
curl() { echo "200"; }
source lib/boucle.sh
set -u
boucle_do_deploy
HELPER
  chmod +x "$helper_script"
  run "$helper_script"
  rm -f "$helper_script"
  assert_success
  assert_output --partial "https://cdn.example.com/master"
  refute_output --partial "unbound variable"
}

@test "post-merge self mode no longer polls for a push pipeline" {
  # The 60-iteration polling loop over forge_pipeline_status_for_ref is dead
  # code — the push of the merge commit starts no deploy pipeline, because
  # every loop job requires a trigger. It must be gone from post-merge.sh.
  run grep -q 'forge_pipeline_status_for_ref' lib/boucle-ci/post-merge.sh
  assert_failure
  run grep -q 'waiting for deploy pipeline' lib/boucle-ci/post-merge.sh
  assert_failure
}

@test ".gitlab-ci.yml: forge backend sourced BEFORE lib/boucle.sh (before_script bootstrap)" {
  # Regression (observed on a consumer, 2026-08): the before_script sourced
  # lib/boucle.sh without bin/forge/*, so set_boucle_label failed with
  # "forge_issue_labels_get: command not found" on every inline job
  # (merger/doctor). Each `source "…lib/boucle.sh"` must be preceded by
  # the forge prelude (common.sh + forge_init).
  line=""
  frozen=0
  while IFS= read -r l; do
    case "$l" in
      *'source "$BOUCLE_HOME/lib/boucle.sh"')
        [ "$frozen" -ge 2 ] || {
          echo "lib/boucle.sh sourced without forge prelude:$LINE" >&2
          return 1
        }
        frozen=0
        ;;
      *'source "$BOUCLE_HOME/bin/forge/common.sh"'*) frozen=1 ;;
      *forge_init*) frozen=2 ;;
      *) [ "$frozen" -ge 1 ] && frozen=$((frozen + 0)) ;;
    esac
    LINE=${LINE:-}
  done <<< "$(cat .gitlab-ci.yml | grep -n 'source \$BOUCLE_HOME/lib/boucle.sh\|source \$BOUCLE_HOME/bin/forge/common.sh\|forge_init')"
}

@test "forge_trigger_role falls back to CI_DEFAULT_BRANCH (never bare 'main')" {
  # Regression (observed on a consumer, 2026-08): forge_trigger_role POSTed the
  # role-trigger pipeline with ref=${BOUCLE_DEFAULT_BRANCH:-main}; the var is
  # never set by GitLab CI, so consumers with master as default branch
  # triggered against a non-existent "main" ref — the curl error was swallowed
  # by `|| true` and the re-trigger silently died. The fallback MUST resolve
  # CI_DEFAULT_BRANCH (GitLab native) before degrading to master.
  run bash -c 'source bin/forge/gitlab.sh && grep -n "CI_DEFAULT_BRANCH" <(declare -f forge_trigger_role) || grep -n "CI_DEFAULT_BRANCH" bin/forge/gitlab.sh'
  assert_success
  assert_output --partial "CI_DEFAULT_BRANCH"
}

# ── S4: merge-conflict escalation ─────────────────────────────────────

@test "boucle_parse_merge_conflicts classifies modify/delete and content" {
  run bash -c 'source lib/boucle.sh; out=$(printf "CONFLICT (modify/delete): src/components/HeroBlock.astro deleted in a19ed86 and modified in HEAD.\nCONFLICT (content): Merge conflict in src/pages/index.astro\nOK line"); boucle_parse_merge_conflicts "$out"'
  assert_success
  assert_output --partial "- src/components/HeroBlock.astro (modify/delete)"
  assert_output --partial "- src/pages/index.astro (content (modify/modify))"
}

@test "boucle_parse_merge_conflicts returns empty on clean output" {
  run bash -c 'source lib/boucle.sh; boucle_parse_merge_conflicts "nothing to rebase"'
  assert_success
  assert_output ""
}

@test "boucle_deepen_rebase_fetch is a no-op on a full clone (no .git/shallow)" {
  run bash -c 'source lib/boucle.sh; [ -f .git/shallow ] && skip "repo is shallow"; boucle_deepen_rebase_fetch'
  assert_success
}

@test "merger detects S4 escalation helper exists (no blind worker retry)" {
  run bash -c 'source lib/boucle.sh; declare -F boucle_escalate_merge_conflict >/dev/null && declare -F boucle_parse_merge_conflicts >/dev/null && echo OK'
  assert_success
  assert_output "OK"
}

@test "boucle_escalate_merge_conflict re-triggers worker below the retry cap" {
  run bash -c '
    source lib/boucle.sh
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    BOUCLE_DEFAULT_BRANCH=main
    BOUCLE_CONFLICT_RETRIES=3
    # forge mocks: no prior conflict-retry notes → retry 1 of 3
    forge_issue_notes() { echo "[]"; }
    forge_issue_note() { echo "note-posted:$1"; }
    set_boucle_label() { echo "label:$*"; }
    chain_to_role() { echo "chain:$*"; }
    boucle_escalate_merge_conflict 55 93 main "CONFLICT (content): Merge conflict in src/pages/index.astro"
  '
  assert_success
  assert_output --partial "chain:55 worker BOUCLE_ITERATION=1"
  assert_output --partial "BOUCLE_CONFLICT_FEEDBACK="
  assert_output --partial "label:55 boucle:todo boucle::status::bot"
}

@test "boucle_escalate_merge_conflict escalates to human at the retry cap" {
  run bash -c '
    source lib/boucle.sh
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    BOUCLE_DEFAULT_BRANCH=main
    BOUCLE_CONFLICT_RETRIES=3
    # forge mocks: 3 prior conflict-retry notes → budget exhausted → human
    forge_issue_notes() { echo "[{\"body\":\"<!-- boucle:conflict-retry 1 -->\"},{\"body\":\"<!-- boucle:conflict-retry 2 -->\"},{\"body\":\"<!-- boucle:conflict-retry 3 -->\"}]"; }
    forge_issue_note() { echo "note-posted:$1|$2"; }
    set_boucle_label() { echo "label:$*"; }
    chain_to_role() { echo "chain:$*"; }
    boucle_escalate_merge_conflict 55 93 main "CONFLICT (content): Merge conflict in src/pages/index.astro"
  '
  assert_success
  assert_output --partial "label:55 boucle:human boucle::status::human"
  refute_output --partial "chain:55 worker"
  assert_output --partial "cannot be merged automatically"
}

@test "boucle_escalate_merge_conflict posts the conflict-retry note BEFORE re-triggering" {
  run bash -c '
    source lib/boucle.sh
    BOUCLE_FORGE_HOST=github.com BOUCLE_PROJECT_ID=1
    BOUCLE_DEFAULT_BRANCH=main
    BOUCLE_CONFLICT_RETRIES=3
    forge_issue_notes() { echo "[]"; }
    forge_issue_note() { echo "note:$1|$2"; }
    set_boucle_label() { echo "label:$*"; }
    chain_to_role() { echo "chain:$*"; }
    boucle_escalate_merge_conflict 55 93 main "CONFLICT (content): Merge conflict in src/pages/index.astro"
  '
  assert_success
  assert_output --partial "note:55|"
  assert_output --partial "boucle:conflict-retry 1"
}

# ── job_link (#33) ────────────────────────────────────────────────────
# Escalation comments state that the loop stopped, never why. job_link is
# the pointer to the transcript that makes them actionable.

extract_job_link() {
  awk '
    /^job_link\(\) \{/ { p = 1 }
    p { print }
    p && /^}/ { exit }
  ' lib/boucle.sh > "$1"
}

@test "job_link: prints nothing when the forge exposes no job URL" {
  TMPF=$(mktemp)
  extract_job_link "$TMPF"
  run bash -c "unset BOUCLE_JOB_URL; source '$TMPF'; job_link"
  assert_success
  assert_output ""
  rm -f "$TMPF"
}

@test "job_link: emits a markdown link to the job when the URL is set" {
  TMPF=$(mktemp)
  extract_job_link "$TMPF"
  run bash -c "BOUCLE_JOB_URL='https://gitlab.example.com/g/p/-/jobs/42'; source '$TMPF'; job_link"
  assert_success
  assert_output --partial "https://gitlab.example.com/g/p/-/jobs/42"
  assert_output --partial "agent-output.log"
  rm -f "$TMPF"
}

@test "job_link: GitHub Actions run URL is derived when CI_JOB_URL is absent" {
  run bash -c "
    unset CI_JOB_URL BOUCLE_JOB_URL
    BOUCLE_JOB_URL=''
    GITHUB_RUN_ID=987
    GITHUB_SERVER_URL='https://github.com'
    GITHUB_REPOSITORY='ankaboot-source/boucle'
    $(sed -n '/^if \[ -z "\$BOUCLE_JOB_URL" \] && \[ -n "\${GITHUB_RUN_ID:-}" \]; then/,/^fi$/p' lib/boucle-ci.sh)
    echo \"\$BOUCLE_JOB_URL\"
  "
  assert_success
  assert_output "https://github.com/ankaboot-source/boucle/actions/runs/987"
}

@test "trigger payload falls back to GITHUB_EVENT_PATH when the workflow expression is empty" {
  # `${{ github.event_path }}` is not exposed to workflow expressions, so the
  # job env arrives with BOUCLE_TRIGGER_PAYLOAD='' and dispatch aborted on every
  # GitHub webhook. The runner variable names the same file.
  run bash -c "
    unset TRIGGER_PAYLOAD
    BOUCLE_TRIGGER_PAYLOAD=''
    GITHUB_EVENT_PATH='/home/runner/work/_temp/_github_workflow/event.json'
    $(grep '^: "\${BOUCLE_TRIGGER_PAYLOAD' lib/boucle-ci.sh)
    echo \"\$BOUCLE_TRIGGER_PAYLOAD\"
  "
  assert_success
  assert_output "/home/runner/work/_temp/_github_workflow/event.json"
}

@test "trigger payload keeps an explicit value over the GitHub fallback" {
  # GitLab passes the payload directly; the GitHub fallback must not clobber it.
  run bash -c "
    unset TRIGGER_PAYLOAD
    BOUCLE_TRIGGER_PAYLOAD='/builds/payload.json'
    GITHUB_EVENT_PATH='/home/runner/event.json'
    $(grep '^: "\${BOUCLE_TRIGGER_PAYLOAD' lib/boucle-ci.sh)
    echo \"\$BOUCLE_TRIGGER_PAYLOAD\"
  "
  assert_success
  assert_output "/builds/payload.json"
}

@test "escalation comments carry the job link" {
  # Every note that asks a human to act, or announces a re-run, must point
  # at the transcript — otherwise the human is told the loop stopped with
  # no way to find out why.
  run grep -c 'Human intervention needed.\$(job_link)' lib/boucle-ci/worker.sh
  assert_success
  run grep -q 'job_link' lib/boucle-ci/reviewer.sh
  assert_success
  run grep -q 'job_link' lib/boucle-ci/merger.sh
  assert_success
}

# ── Send-only notification webhook (#34) ──────────────────────────────
# The two gates that need a human (spec, MR) arrive in the forge's email
# stream with the same weight as a label tweak. This pushes them out.
# Send-only: boucle POSTs, nothing listens (CONTEXT.md §7 — no server).

extract_notify() {
  awk '
    /^boucle_notify\(\) \{/ { p = 1 }
    p { print }
    p && /^}/ { exit }
  ' lib/boucle.sh > "$1"
}

@test "notify: silent when BOUCLE_NOTIFY_URL is unset (default)" {
  TMPF=$(mktemp)
  extract_notify "$TMPF"
  run bash -c "unset BOUCLE_NOTIFY_URL; source '$TMPF'; boucle_notify 42 'boucle:approval'"
  assert_success
  assert_output ""
  rm -f "$TMPF"
}

@test "notify: an unreachable webhook warns and returns 0 (fail-open)" {
  # A dead webhook must never block the loop — same rule as auto-update.
  TMPF=$(mktemp)
  extract_notify "$TMPF"
  run bash -c "set -e; export BOUCLE_NOTIFY_URL='http://127.0.0.1:9/dead' BOUCLE_DND_ENABLED=false; source '$TMPF'; boucle_notify 42 'boucle:approval' 2>&1"
  assert_success
  assert_output --partial "webhook POST failed"
  rm -f "$TMPF"
}

@test "notify: routine transitions are not notifiable" {
  # Notifying every state change gets the channel muted within a day.
  TMPF=$(mktemp)
  extract_notify "$TMPF"
  for label in boucle:working boucle:review boucle:todo boucle:done boucle:merging; do
    run bash -c "export BOUCLE_NOTIFY_URL='http://127.0.0.1:9/dead' BOUCLE_DND_ENABLED=false; source '$TMPF'; boucle_notify 42 '$label' 2>&1"
    assert_success
    assert_output ""
  done
  rm -f "$TMPF"
}

@test "notify: BOUCLE_NOTIFY_EVENTS narrows which transitions fire" {
  TMPF=$(mktemp)
  extract_notify "$TMPF"
  run bash -c "export BOUCLE_NOTIFY_URL='http://127.0.0.1:9/dead' BOUCLE_NOTIFY_EVENTS='approval' BOUCLE_DND_ENABLED=false; source '$TMPF'; boucle_notify 42 'boucle:spec-review' 2>&1"
  assert_success
  assert_output ""
  run bash -c "export BOUCLE_NOTIFY_URL='http://127.0.0.1:9/dead' BOUCLE_NOTIFY_EVENTS='approval' BOUCLE_DND_ENABLED=false; source '$TMPF'; boucle_notify 42 'boucle:approval' 2>&1"
  assert_success
  assert_output --partial "webhook POST failed"
  rm -f "$TMPF"
}

@test "notify: suppressed inside the DND window" {
  # The point of a quiet window is not being contacted during it.
  TMPF=$(mktemp)
  extract_notify "$TMPF"
  # 23:00 UTC sits inside the default 22:00-07:00 window.
  NOW=$(date -u -d '2026-01-15 23:00:00' +%s 2> /dev/null || date -u -j -f '%Y-%m-%d %H:%M:%S' '2026-01-15 23:00:00' +%s)
  run bash -c "export BOUCLE_HOME='$PWD' BOUCLE_NOTIFY_URL='http://127.0.0.1:9/dead' BOUCLE_DND_ENABLED=true BOUCLE_DND_TZ=UTC BOUCLE_DND_NOW=$NOW; source '$TMPF'; boucle_notify 42 'boucle:approval' 2>&1"
  assert_success
  assert_output --partial "inside the DND window"
  refute_output --partial "webhook POST failed"
  rm -f "$TMPF"
}

@test "notify: fires outside the DND window" {
  TMPF=$(mktemp)
  extract_notify "$TMPF"
  NOW=$(date -u -d '2026-01-15 12:00:00' +%s 2> /dev/null || date -u -j -f '%Y-%m-%d %H:%M:%S' '2026-01-15 12:00:00' +%s)
  run bash -c "export BOUCLE_HOME='$PWD' BOUCLE_NOTIFY_URL='http://127.0.0.1:9/dead' BOUCLE_DND_ENABLED=true BOUCLE_DND_TZ=UTC BOUCLE_DND_NOW=$NOW; source '$TMPF'; boucle_notify 42 'boucle:approval' 2>&1"
  assert_success
  assert_output --partial "webhook POST failed"
  rm -f "$TMPF"
}

@test "notify: an unknown format warns and falls back to slack" {
  TMPF=$(mktemp)
  extract_notify "$TMPF"
  run bash -c "export BOUCLE_NOTIFY_URL='http://127.0.0.1:9/dead' BOUCLE_NOTIFY_FORMAT=carrier-pigeon BOUCLE_DND_ENABLED=false; source '$TMPF'; boucle_notify 42 'boucle:approval' 2>&1"
  assert_success
  assert_output --partial "unknown BOUCLE_NOTIFY_FORMAT"
  rm -f "$TMPF"
}

@test "notify: approval wording resolves the forge MR/PR term before the case uses it" {
  # `waiting` expands $mr_term. Defining it AFTER the case is an unbound
  # variable under `set -u` on the approval path (and hardcoding it ignores
  # GitHub's PR wording). This was a self-referencing assignment
  # (`mr_term=$mr_term`) that shellcheck's SC2269 now catches.
  TMPF=$(mktemp)
  TMPBODY=$(mktemp)
  extract_notify "$TMPF"
  run bash -c "set -u
    export BOUCLE_NOTIFY_URL='http://127.0.0.1:9/dead' BOUCLE_DND_ENABLED=false
    forge_mr_term() { echo PR; }
    curl() { printf '%s' \"\$body\" > '$TMPBODY'; }
    source '$TMPF'
    boucle_notify 42 'boucle:approval'"
  assert_success
  run grep -q 'Review and approve the PR' "$TMPBODY"
  assert_success
  rm -f "$TMPF" "$TMPBODY"
}

@test "notify: hooked on the transition, not on the state" {
  # The doctor sweep re-applies labels that are already set. Notifying on
  # presence rather than on change would re-fire on every sweep.
  run grep -A3 'forge_issue_labels_set "\$iid" "\$merged"' lib/boucle.sh
  assert_success
  run bash -c "grep -B2 'boucle_notify \"\$iid\" \"\$new\"' lib/boucle.sh | grep -c 'grep -qx \"\$new\"'"
  assert_output "1"
}

# ── File-impact marker parsing (file gate, MR 1) ────────────────────────
# parse_files_marker <notes_json> is a pure parser (no forge calls) that
# extracts the comma-separated paths from the NEWEST `<!-- boucle:files
# v=1 paths=... -->` marker note. Fail-open by construction: absent /
# malformed / unreadable marker → empty (the caller treats empty as "no
# claim = no gate").

@test "parse_files_marker extracts paths from a single matching note" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    forge_issue_get() { :; }
    source lib/boucle.sh
    notes='"'"'[{"id":1,"created_at":"2026-01-01T00:00:00Z","body":"<!-- boucle:files v=1 paths=src/components/Card.astro,src/styles/base.css -->"}]'"'"'
    parse_files_marker "$notes"
  '
  assert_success
  assert_output "src/components/Card.astro,src/styles/base.css"
}

@test "parse_files_marker returns empty when no marker note exists" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    forge_issue_get() { :; }
    source lib/boucle.sh
    parse_files_marker "[]"
  '
  assert_success
  assert_output ""
}

@test "parse_files_marker picks the newest marker by created_at (F5)" {
  # Duplicate markers from a failed update: the NEWEST by created_at wins.
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    forge_issue_get() { :; }
    source lib/boucle.sh
    notes='"'"'[{"id":1,"created_at":"2026-01-01T00:00:00Z","body":"<!-- boucle:files v=1 paths=old.astro -->"},{"id":2,"created_at":"2026-01-02T00:00:00Z","body":"<!-- boucle:files v=1 paths=new.astro -->"}]'"'"'
    parse_files_marker "$notes"
  '
  assert_success
  assert_output "new.astro"
}

@test "parse_files_marker returns empty for a malformed marker (no paths=)" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    forge_issue_get() { :; }
    source lib/boucle.sh
    notes='"'"'[{"id":1,"created_at":"2026-01-01T00:00:00Z","body":"<!-- boucle:files v=1 -->"}]'"'"'
    parse_files_marker "$notes"
  '
  assert_success
  assert_output ""
}

@test "parse_files_marker returns empty for empty input" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    forge_issue_get() { :; }
    source lib/boucle.sh
    parse_files_marker ""
  '
  assert_success
  assert_output ""
}

@test "parse_files_marker ignores non-marker notes in the same list" {
  # A list mixing ordinary bot/human notes with the marker must extract
  # only the marker note'"'"'s paths.
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    forge_issue_get() { :; }
    source lib/boucle.sh
    notes='"'"'[{"id":1,"created_at":"2026-01-01T00:00:00Z","body":"VERDICT: PASS"},{"id":2,"created_at":"2026-01-02T00:00:00Z","body":"<!-- boucle:files v=1 paths=src/pages/index.astro -->"}]'"'"'
    parse_files_marker "$notes"
  '
  assert_success
  assert_output "src/pages/index.astro"
}

# ── Recurring-theme marker parsing ─────────────────────────────────────

@test "parse_recurring_marker extracts refs from a single matching note" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    forge_issue_get() { :; }
    source lib/boucle.sh
    notes='"'"'[{"id":1,"created_at":"2026-01-01T00:00:00Z","body":"## Recurring theme\n<!-- boucle:recurring v=1 refs=42,67 -->"}]'"'"'
    parse_recurring_marker "$notes"
  '
  assert_success
  assert_output "42,67"
}

@test "parse_recurring_marker drops the issue's own iid from the refs" {
  # Recurring means a PRIOR issue of the same class. A marker that names the
  # issue it is posted on is a self-reference: it must not flag the issue as
  # recurring.
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    forge_issue_get() { :; }
    source lib/boucle.sh
    notes='"'"'[{"id":1,"created_at":"2026-01-01T00:00:00Z","body":"<!-- boucle:recurring v=1 refs=42,415 -->"}]'"'"'
    parse_recurring_marker "$notes" 415
  '
  assert_success
  assert_output "42"
}

@test "parse_recurring_marker returns empty when the only ref is the issue itself" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    forge_issue_get() { :; }
    source lib/boucle.sh
    notes='"'"'[{"id":1,"created_at":"2026-01-01T00:00:00Z","body":"<!-- boucle:recurring v=1 refs=415 -->"}]'"'"'
    parse_recurring_marker "$notes" 415
  '
  assert_success
  assert_output ""
}

@test "parse_recurring_marker returns empty when no marker note exists" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    forge_issue_get() { :; }
    source lib/boucle.sh
    parse_recurring_marker "[]"
  '
  assert_success
  assert_output ""
}

@test "parse_recurring_marker picks the newest marker by created_at" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    forge_issue_get() { :; }
    source lib/boucle.sh
    notes='"'"'[{"id":1,"created_at":"2026-01-01T00:00:00Z","body":"<!-- boucle:recurring v=1 refs=11 -->"},{"id":2,"created_at":"2026-01-02T00:00:00Z","body":"<!-- boucle:recurring v=1 refs=22,33 -->"}]'"'"'
    parse_recurring_marker "$notes"
  '
  assert_success
  assert_output "22,33"
}

@test "parse_recurring_marker returns empty for a malformed marker (no refs=)" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    forge_issue_get() { :; }
    source lib/boucle.sh
    notes='"'"'[{"id":1,"created_at":"2026-01-01T00:00:00Z","body":"<!-- boucle:recurring v=1 -->"}]'"'"'
    parse_recurring_marker "$notes"
  '
  assert_success
  assert_output ""
}

@test "parse_recurring_marker returns empty for empty input" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    forge_issue_get() { :; }
    source lib/boucle.sh
    parse_recurring_marker ""
  '
  assert_success
  assert_output ""
}

@test "parse_recurring_marker ignores non-marker notes in the same list" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    forge_issue_get() { :; }
    source lib/boucle.sh
    notes='"'"'[{"id":1,"created_at":"2026-01-01T00:00:00Z","body":"VERDICT: PASS"},{"id":2,"created_at":"2026-01-02T00:00:00Z","body":"<!-- boucle:recurring v=1 refs=99 -->"}]'"'"'
    parse_recurring_marker "$notes"
  '
  assert_success
  assert_output "99"
}

# ── set_boucle_label: context-tag preservation ─────────────────────────

@test "set_boucle_label preserves the recurring tag across a state transition" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    forge_issue_get() { :; }
    boucle_mono_user() { return 1; }
    forge_issue_labels_get() { echo "boucle:recurring,frontend,boucle:triage,boucle::status::bot"; }
    forge_issue_labels_set() { echo "LABELS_SET:$2"; }
    boucle_notify() { :; }
    forge_issue_assign() { :; }
    source lib/boucle.sh
    set_boucle_label 10 "boucle:working" "boucle::status::bot"
  '
  assert_success
  assert_output --partial "boucle:recurring"
  assert_output --partial "boucle:working"
  assert_output --partial "frontend"
}

@test "set_boucle_label preserves the recurring tag in mono-user mode" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    forge_issue_get() { :; }
    boucle_mono_user() { return 0; }
    forge_issue_labels_get() { echo "boucle:recurring,size:m,boucle:todo"; }
    forge_issue_labels_set() { echo "LABELS_SET:$2"; }
    boucle_notify() { :; }
    source lib/boucle.sh
    set_boucle_label 10 "boucle:working" "boucle::status::bot"
  '
  assert_success
  assert_output --partial "boucle:recurring"
  assert_output --partial "boucle:working"
}

@test "set_boucle_label does not fabricate the recurring tag when absent" {
  run bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    forge_issue_get() { :; }
    boucle_mono_user() { return 0; }
    forge_issue_labels_get() { echo "boucle:todo"; }
    forge_issue_labels_set() { echo "LABELS_SET:$2"; }
    boucle_notify() { :; }
    source lib/boucle.sh
    set_boucle_label 10 "boucle:working" "boucle::status::bot"
  '
  assert_success
  refute_output --partial "boucle:recurring"
}

# ── File-impact marker refresh (worker job, MR 1) — F1 guard ────────────
# The refresh is embedded in boucle_ci_worker() (lib/boucle-ci/worker.sh) —
# too integration-coupled to unit-test in bats without a real git repo +
# forge API. We assert the F1 guard condition (skip the refresh when the
# branch has no commits ahead, preserving the last non-empty marker) is
# present in the extracted worker.sh (the inline .gitlab-ci.yml copy was
# replaced by `bin/boucle-ci worker`, refactor 6fb09f7).

@test "worker refresh: F1 guard present in lib/boucle-ci/worker.sh" {
  # The refresh must be gated on a non-empty `git log origin/<default>..HEAD
  # --oneline` — after an adaptive reset the branch has no commits ahead and
  # the claim must NOT be cleared mid-flight.
  run grep -nE 'git log "origin/\$BOUCLE_DEFAULT_BRANCH\.\.HEAD" --oneline' lib/boucle-ci/worker.sh
  assert_success
  run grep -nE 'file-impact marker refresh SKIPPED' lib/boucle-ci/worker.sh
  assert_success
}

@test "worker refresh: best-effort on forge API failure (fail-open)" {
  # A forge API failure during the refresh must log a warning and continue —
  # it must never fail the job (the gate falls back to the stale prediction).
  run grep -nE 'WARN: marker note (update|post) failed' lib/boucle-ci/worker.sh
  assert_success
}

@test "worker refresh: marker note is human-visible (not an empty comment)" {
  # The marker note body is posted as a forge comment that humans see. A body
  # that is only HTML comments (<!-- boucle:files v=1 ... -->) renders as an
  # empty comment on GitHub/GitLab — looks like a glitch. The marker MUST
  # carry a human-visible label so the comment is legible, while keeping the
  # machine marker intact for parse_files_marker (jq contains() still matches).
  # Machine marker still present (single-line grep on the assignment region).
  run grep -nE 'boucle:files v=1 paths=\$refresh_paths' lib/boucle-ci/worker.sh
  assert_success
  # The marker_body assignment must NOT start with an HTML comment — it must
  # lead with visible text so the posted note is not an empty comment.
  run bash -c "awk '/marker_body=/{print; exit}' lib/boucle-ci/worker.sh"
  assert_success
  refute_output --partial 'marker_body="<!--'
}

@test "reviewer: approval message uses forge-aware MR/PR wording" {
  # The reviewer PASS appends an approval instruction to the verdict
  # comment. Hardcoding "MR !<iid>" produces GitLab wording on GitHub,
  # where the forge-native reference is "PR #<iid>". The instruction MUST
  # use forge_mr_ref / forge_mr_term so the wording matches the forge
  # (Regression: a consumer comment used GitLab wording on a GitHub PR).
  # Grep the approval_suffix block (10 lines around the assignment).
  run bash -c "grep -n -B10 'approval_suffix=' lib/boucle-ci/reviewer.sh"
  assert_success
  refute_output --partial 'MR !%s'
  refute_output --partial 'MR !${MR_IID'
  assert_output --partial 'forge_mr_ref'
  assert_output --partial 'forge_mr_term'
  # The approval instruction must be forge-aware too (GitHub has no Approve
  # button — Regression: an incident on a consumer told the user to "click Approve").
  assert_output --partial 'forge_mr_approve_instruction'
  refute_output --partial 'click the **Approve** button'
}

@test "reviewer PASS: amends the verdict comment with the approval-request marker (mono-user)" {
  # In mono-user mode on GitHub, self-review is blocked — the human
  # approves with a 👍 reaction (GitLab) or `approved` reply (GitHub) on
  # the verdict comment. The reviewer MUST amend the verdict comment with
  # the boucle:approval-request marker (via forge_mr_note_update), so the
  # doctor can find it by marker and poll its reactions. The marker is
  # folded into the verdict comment — one comment instead of two.
  # The marker is built into approval_suffix, which is appended to the
  # verdict body and posted via forge_mr_note_update.
  run bash -c "grep -n 'boucle:approval-request' lib/boucle-ci/reviewer.sh"
  assert_success
  assert_output --partial 'boucle:approval-request'
  run bash -c "grep -n 'forge_mr_note_update' lib/boucle-ci/reviewer.sh"
  assert_success
}

@test "doctor: mono-user approval polls reactions on the PR approval-request note (no auto-merge on VERDICT: PASS)" {
  # The old doctor auto-detected VERDICT: PASS in PR notes and merged — no
  # human signal. The new contract: poll for a 👍 reaction on the
  # boucle:approval-request note, and MUST NOT treat VERDICT: PASS alone
  # as an approval signal.
  # (1) No jq filter uses VERDICT: PASS as an approval trigger.
  run bash -c "grep -nE 'jq.*VERDICT: PASS|select.*VERDICT: PASS' lib/boucle-ci/doctor.sh"
  assert_failure
  # (2) The doctor has a helper that polls reactions on the approval-request note.
  run bash -c "awk '/doctor_mr_approval_emoji\\(\\) \\{/,/^  \\}/' lib/boucle-ci/doctor.sh | grep forge_note_reactions"
  assert_success
}

# ── Mono-user MR-approval gate (emoji-reaction) ───────────────────────
# Regression suite for an incident on a consumer (2026-08-18): in mono-user mode the
# doctor auto-merged on the reviewer'"'"'s PASS verdict comment alone — no
# human ever approved. The human MR gate documented in LOOP.md ("MR approval
# stays human-gated") was silently removed. These tests pin the fix: the
# gate is a 👍 emoji on the reviewer'"'"s approval-request note on the PR,
# polled by the doctor — the same mechanism as the spec gate.

@test "reviewer: PASS message branches by mono-user mode (emoji vs Approve)" {
  # The PASS message MUST tell the human which action approves the merge:
  #  - mono-user: react with 👍 on the PASS comment (self-approval unreliable)
  #  - bot mode: click Approve / submit an approving review (native, works)
  run bash -c "grep -n 'boucle_mono_user' lib/boucle-ci/reviewer.sh"
  assert_success
  assert_output --partial 'boucle_mono_user'
}

@test "reviewer: race-condition recovery is skipped in mono-user mode" {
  # The race-recovery block polls forge_mr_approvals to catch a human who
  # approved the MR BEFORE the reviewer PASSed. In mono-user mode, native
  # self-approval is unreliable, so polling it is dead code AND would
  # short-circuit the new emoji gate. The block MUST be guarded by
  # `! boucle_mono_user` so it only runs in bot mode.
  run bash -c "grep -c 'boucle_mono_user' lib/boucle-ci/reviewer.sh || true"
  assert_success
  count=${output}
  [ "$count" -ge 2 ] || { echo "expected >=2 boucle_mono_user refs, got $count"; false; }
}

@test "reviewer: amends verdict comment with approval-request marker in mono-user mode" {
  # The reviewer MUST amend the verdict comment (forge_mr_note_update)
  # carrying the boucle:approval-request marker in mono-user mode, so the
  # doctor can find it by marker and poll its reactions for the 👍.
  run bash -c "grep -n 'boucle:approval-request' lib/boucle-ci/reviewer.sh"
  assert_success
  assert_output --partial 'boucle:approval-request'
  run bash -c "grep -n 'forge_mr_note_update' lib/boucle-ci/reviewer.sh"
  assert_success
}

@test "doctor: no VERDICT PASS auto-approve block remains" {
  # The old mono-user recovery treated the reviewer'"'"'s PASS verdict bot
  # comment as the approval signal and merged with no human action. The
  # string "VERDICT: PASS" must NOT appear anywhere in doctor.sh — not in
  # code, not in comments.
  run bash -c "grep -c 'VERDICT: PASS' lib/boucle-ci/doctor.sh || true"
  assert_success
  assert_output "0"
}

@test "doctor: doctor_mr_approval_emoji helper polls forge_note_reactions" {
  # The new human MR gate: the doctor polls the approval-request note on
  # the PR for a canonical approval emoji via forge_note_reactions.
  run bash -c "awk '/doctor_mr_approval_emoji\(\) \{/,/^  \}/' lib/boucle-ci/doctor.sh | grep forge_note_reactions"
  assert_success
  assert_output --partial 'forge_note_reactions'
}

@test "doctor: mono-user recovery calls doctor_mr_approval_emoji (not VERDICT detect)" {
  # Both recovery paths (boucle:working/review and boucle:human/approval)
  # MUST call doctor_mr_approval_emoji in mono-user mode, not the old
  # jq VERDICT: PASS detection.
  run bash -c "grep -n 'doctor_mr_approval_emoji' lib/boucle-ci/doctor.sh"
  assert_success
  # At least 3 lines: 1 definition + 2 call sites.
  count=$(/usr/bin/grep -c 'doctor_mr_approval_emoji' lib/boucle-ci/doctor.sh)
  [ "$count" -ge 3 ] || { echo "expected >=3, got $count"; false; }
}

# ── Quality gate on the loop's own commits (#51) ──────────────────────
# 37 of 40 consecutive commits reached the default branch unlinted because
# worker commits carried [skip ci], which disables the check job. The
# anti-feedback guard was never [skip ci] — it lives in bin/update.

@test "gate: the worker prompt does not ask for [skip ci]" {
  run bash -c "grep -c 'skip ci' bin/jc || true"
  assert_output "0"
}

@test "gate: the worker's commits do not carry [skip ci]" {
  run bash -c "grep -c 'skip ci' lib/boucle-ci/worker.sh || true"
  assert_output "0"
}

@test "gate: the worker agent is told NOT to add it, and why" {
  run grep -q 'Do NOT add `\[skip ci\]`' .jcode/agents/worker.md
  assert_success
  # The reason must travel with the rule, or the next edit restores it.
  run grep -q 'every loop job requires a pipeline trigger' .jcode/agents/worker.md
  assert_success
}

@test "gate: the anti-feedback guard is in bin/update, not in a commit marker" {
  run grep -q 'BOUCLE_PIPELINE_SOURCE:-}" = "push"' bin/update
  assert_success
}

@test "gate: no loop job can start from a push pipeline" {
  # This is what makes dropping [skip ci] safe: a worker push cannot begin
  # another iteration because every loop job requires a trigger.
  run python3 -c "
import yaml, sys
d = yaml.safe_load(open('.gitlab-ci.yml'))
loop = ['dispatch','triage','worker','reviewer','merger','post-merge','catchup','e2e']
bad = []
for name in loop:
    allow = [r.get('if','') for r in d[name].get('rules',[]) if r.get('when','on_success') != 'never']
    if not all('trigger' in c for c in allow):
        bad.append((name, allow))
print('OK' if not bad else 'LOOP JOB RUNNABLE ON PUSH: %s' % bad)
"
  assert_output "OK"
}

@test "gate: check runs on worker branches" {
  run python3 -c "
import yaml
d = yaml.safe_load(open('.gitlab-ci.yml'))
allow = [r.get('if','') for r in d['check'].get('rules',[]) if r.get('when','on_success') != 'never']
print('OK' if any('boucle' in c for c in allow) else 'MISSING: %s' % allow)
"
  assert_output "OK"
}

# ── Non-goals in the spec (#4, from nexu-io/looper) ───────────────────
# Acceptance criteria say what must become true; nothing said what must
# stay false. So the worker was graded only on what it had to satisfy —
# the cheapest way to satisfy a criterion wins — and the reviewer had no
# basis to FAIL work that ticked every box while doing something nobody
# asked for.

@test "non-goals: triage emits the block in its comment format" {
  # Non-goals are the third `###` block of the merged `## Criteria` section.
  run grep -q '^  ### Non-goals' .jcode/agents/triage.md
  assert_success
  # And in the full example, not only the compact listing.
  run bash -c "grep -c '^### Non-goals' .jcode/agents/triage.md"
  assert_output "1"
}

@test "non-goals: triage is told what one is, and what one is not" {
  run grep -q 'Write the `### Non-goals` block' .jcode/agents/triage.md
  assert_success
  # The distinction that keeps the section from filling with restated criteria.
  run grep -q 'NOT a criterion phrased negatively' .jcode/agents/triage.md
  assert_success
  # No padding when there is nothing real to exclude.
  run grep -q '(none)' .jcode/agents/triage.md
  assert_success
}

@test "non-goals: state.md carries them from the triage comment" {
  # Seeded from the `### Non-goals` block of `## Criteria`, falling back to
  # the standalone `## Non-goals` section on specs predating the merge.
  run grep -q 'spec_criteria_block "$triage_comment" "Non-goals" "Non-goals"' lib/boucle-ci/worker.sh
  assert_success
}

@test "non-goals: the worker treats them as binding, not advisory" {
  run grep -q 'Non-goals are binding' .jcode/agents/worker.md
  assert_success
  # A worker that disagrees must say so rather than cross it silently.
  run grep -q 'Do not' .jcode/agents/worker.md
  assert_success
}

@test "non-goals: a violated one is a FAIL for the reviewer" {
  run grep -q 'crossing a non-goal is a \*\*FAIL\*\*' .jcode/agents/reviewer.md
  assert_success
  # And a human comment can lift one, exactly as it amends a criterion.
  run grep -q 'A human comment may lift a non-goal' .jcode/agents/reviewer.md
  assert_success
}

@test "reviewer prompt: the doc-conformance section appears once" {
  # It was duplicated — the second copy a strictly less detailed version of
  # the first, re-billed on every reviewer run.
  run bash -c "grep -c '^## Doc conformance review' .jcode/agents/reviewer.md"
  assert_output "1"
}

@test "authority: the rule is in the lessons contract, not buried" {
  # LESSONS.yml, not AGENTS.md: bin/check-lessons rejects lessons above the
  # historical baseline in AGENTS.md, because bin/update overwrites it on
  # consumers.
  run grep -q 'Name the authority before enforcing it' LESSONS.yml
  assert_success
  run grep -q 'why is it not the agent' LESSONS.yml
  assert_success
}

# ── Note tagging: authorship by marker, never by identity (#97) ───────
# CI tags every injected note `[<author> — boucle]` when its body carries
# the `<!-- boucle:agent -->` stamp, `[<author> — human]` otherwise — so
# agents classify by the tag, which discriminates even in mono-user mode
# (where the account is shared and identity discriminates nothing).

@test "note tagging: all four injection sites use the same marker-derived jq expression" {
  # Anti-drift: the worker (MR feedback + issue notes) and the reviewer (MR
  # feedback + issue notes) must keep the identical tagging expression.
  # grep -A1 captures the two continuation lines of each jq pipeline.
  run bash -c "grep -A1 'contains(\"<!-- boucle:state\") | not) | \"\[\\\\(.author.username' lib/boucle-ci/worker.sh lib/boucle-ci/reviewer.sh | grep -c 'unknown\") — \\\\(if ((.body // \"\") | contains(\"<!-- boucle:agent -->\"))'"
  assert_output "4"
}

@test "note tagging: the tag derives from the marker, not the account" {
  # Same author, two bodies — only the stamped one is tagged boucle.
  run jq -r '[.[] | select(.system == false or .system == null) | select((.body // "") | contains("<!-- boucle:state") | not) | "[\(.author.username // .author.name // "unknown") — \(if ((.body // "") | contains("<!-- boucle:agent -->")) then "boucle" else "human" end)] \(.body)"] | .[]' <<'EOF'
[
  {"author":{"username":"baderdean"},"system":false,"body":"<!-- boucle:agent -->\nverdict body"},
  {"author":{"username":"baderdean"},"system":false,"body":"c'est card-7.svg, pas card-6.svg"},
  {"author":{"username":"baderdean"},"system":true,"body":"system note"}
]
EOF
  assert_success
  assert_output --partial "[baderdean — boucle] <!-- boucle:agent -->"
  assert_output --partial "[baderdean — human] c'est card-7.svg, pas card-6.svg"
  # System notes are filtered out entirely.
  refute_output --partial "system note"
}

@test "note tagging: a boucle:state note is never injected" {
  run jq -r '[.[] | select(.system == false or .system == null) | select((.body // "") | contains("<!-- boucle:state") | not) | "[\(.author.username // .author.name // "unknown") — \(if ((.body // "") | contains("<!-- boucle:agent -->")) then "boucle" else "human" end)] \(.body)"] | .[]' <<'EOF'
[
  {"author":{"username":"baderdean"},"system":false,"body":"<!-- boucle:state v=1 -->\nstate note"},
  {"author":{"username":"baderdean"},"system":false,"body":"real human note"}
]
EOF
  assert_success
  refute_output --partial "state note"
  assert_output --partial "[baderdean — human] real human note"
}
# ── Deploy retry on a transient provider failure ──────────────────────────
#
# boucle_do_deploy ran BOUCLE_DEPLOY_CMD exactly once, while the URL health
# check just below it already retried 6× with backoff. A provider-side upload
# error (Cloudflare Pages POST /pages/assets/upload, 5xx mid-batch) therefore
# reddened the deploy job and stranded production on the previous build, even
# though the identical manual retry succeeded. The retry is bounded and fires
# only for an attempt that FAILED and emitted no URL: a deploy that already
# printed a URL is never re-run, and keeps the historical WARN path.

# deploy_fixture <path> <succeed_on_attempt>
#   Writes a deploy command that records each invocation in
#   $BATS_TEST_TMPDIR/attempts, prints a wrangler-shaped upload line, and
#   fails WITHOUT a URL unless this is the <succeed_on_attempt>-th call
#   (0 = never succeeds). The counter lives outside the command so the test
#   can observe how many attempts ran.
deploy_fixture() {
  local path="$1" succeed_on="$2"
  cat > "$path" << 'SCRIPT'
#!/usr/bin/env bash
n=$(cat "$BATS_TEST_TMPDIR/attempts" 2> /dev/null || echo 0)
n=$((n + 1))
echo "$n" > "$BATS_TEST_TMPDIR/attempts"
echo "Uploading... (2680/3732)"
SCRIPT
  if [ "$succeed_on" = "0" ]; then
    cat >> "$path" << 'SCRIPT'
echo "✘ [ERROR] Failed to upload files. Please try again."
exit 1
SCRIPT
  else
    cat >> "$path" << SCRIPT
if [ "\$n" -lt $succeed_on ]; then
  echo "✘ [ERROR] Failed to upload files. Please try again."
  exit 1
fi
echo "Deployed https://example.com"
SCRIPT
  fi
  chmod +x "$path"
}

# deploy_hang_fixture <path>
#   Attempt 1 never returns (the observed Cloudflare symptom: the upload is
#   accepted, then silence); attempt 2 publishes. `exec` replaces the script
#   process with the sleep, so the watchdog's TERM reaches it directly.
deploy_hang_fixture() {
  local path="$1"
  cat > "$path" << 'SCRIPT'
#!/usr/bin/env bash
n=$(cat "$BATS_TEST_TMPDIR/attempts" 2> /dev/null || echo 0)
n=$((n + 1))
echo "$n" > "$BATS_TEST_TMPDIR/attempts"
echo "Uploading... (2680/3732)"
if [ "$n" -lt 2 ]; then
  exec sleep 30
fi
echo "Deployed https://example.com"
SCRIPT
  chmod +x "$path"
}

# deploy_driver <path> <fixture> <attempts> <delays> [stub-sleep] [budget] [attempt-timeout]
#   Writes a driver that runs boucle_do_deploy with stdout and stderr captured
#   SEPARATELY (the stdout contract is the URL alone), then reports rc, the
#   elapsed seconds and the attempt count. `stub-sleep` replaces `sleep` with a
#   recorder so the default backoff ladder can be asserted without waiting —
#   never combine it with `attempt-timeout`, whose watchdog needs a real sleep.
#   `budget` sets BOUCLE_DEPLOY_RETRY_BUDGET (wall-clock retry ceiling) and
#   `attempt-timeout` sets BOUCLE_DEPLOY_ATTEMPT_TIMEOUT (per-attempt ceiling);
#   empty leaves the default in place.
deploy_driver() {
  local path="$1" fixture="$2" attempts="$3" delays="$4" sleep_stub="${5:-}" budget="${6:-}" attempt_timeout="${7:-}"
  cat > "$path" << DRIVER
#!/usr/bin/env bash
set -u
BOUCLE_DEPLOY_MODE=self
BOUCLE_DEPLOY_URL_REGEX="https://[a-zA-Z0-9./-]+"
BOUCLE_DEPLOY_ATTEMPTS="$attempts"
BOUCLE_DEPLOY_RETRY_DELAYS="$delays"
BOUCLE_DEPLOY_CMD="$fixture"
BOUCLE_BUILD_CMD="echo BUILD_RAN"
BOUCLE_BUILD_OUTPUT=""
BOUCLE_DEFAULT_BRANCH=main
BOUCLE_FORGE_HOST=github.com
BOUCLE_PROJECT_ID=1
curl() { echo "200"; }
rm -f "$BATS_TEST_TMPDIR/attempts"
DRIVER
  if [ -n "$budget" ]; then
    echo "BOUCLE_DEPLOY_RETRY_BUDGET=\"$budget\"" >> "$path"
  fi
  if [ -n "$attempt_timeout" ]; then
    echo "BOUCLE_DEPLOY_ATTEMPT_TIMEOUT=\"$attempt_timeout\"" >> "$path"
  fi
  if [ "$sleep_stub" = "stub-sleep" ]; then
    echo 'sleep() { echo "SLEPT:$1"; }' >> "$path"
  fi
  cat >> "$path" << 'DRIVER'
source lib/boucle.sh
start=$SECONDS
out=$(boucle_do_deploy 2> "$BATS_TEST_TMPDIR/stderr")
rc=$?
echo "ELAPSED=$((SECONDS - start))"
echo "OUT=[$out]"
echo "RC=$rc"
echo "ATTEMPTS=$(cat "$BATS_TEST_TMPDIR/attempts" 2> /dev/null || echo 0)"
echo "UPLOADS=$(grep -c 'Uploading' "$BATS_TEST_TMPDIR/stderr" || true)"
cat "$BATS_TEST_TMPDIR/stderr"
exit "$rc"
DRIVER
  chmod +x "$path"
}

@test "boucle_do_deploy retries a deploy that failed without a URL, then returns the URL" {
  local driver fixture
  driver=$(mktemp)
  fixture=$(mktemp)
  deploy_fixture "$fixture" 3
  deploy_driver "$driver" "$fixture" 3 "0 0"
  run "$driver"
  rm -f "$driver" "$fixture"
  assert_success
  # stdout carries the URL and nothing else; every diagnostic goes to stderr.
  assert_output --partial "OUT=[https://example.com]"
  assert_output --partial "RC=0"
  assert_output --partial "ATTEMPTS=3"
  # One stderr notice per retried attempt.
  assert_output --partial "deploy: attempt 2/3"
  assert_output --partial "deploy: attempt 2/3 failed (rc=1, no URL emitted)"
  assert_output --partial "deploy: retrying in 0s (transient provider failure)"
  assert_output --partial "deploy: attempt 3/3"
  refute_output --partial "deploy: attempt 4"
  # Every attempt is preserved once in the single end-of-run dump.
  assert_output --partial "--- deploy attempt 3/3 ---"
  assert_output --partial "UPLOADS=3"
  # The injected backoff really is 0 — the suite must not sleep for real.
  local elapsed
  elapsed=$(echo "$output" | sed -n 's/^ELAPSED=//p')
  [ "$elapsed" -le 3 ]
}

@test "boucle_do_deploy stops after BOUCLE_DEPLOY_ATTEMPTS failures and dumps the log once" {
  local driver fixture
  driver=$(mktemp)
  fixture=$(mktemp)
  deploy_fixture "$fixture" 0
  deploy_driver "$driver" "$fixture" 3 "0 0"
  run "$driver"
  rm -f "$driver" "$fixture"
  assert_failure
  assert_output --partial "RC=1"
  # Exactly M attempts: bounded, no unbounded loop.
  assert_output --partial "ATTEMPTS=3"
  assert_output --partial "FAIL: deploy exited 1 with no URL"
  # Each attempt's output appears exactly once (the dump is emitted at the end,
  # not per attempt) — no duplicated evidence, nothing lost either.
  assert_output --partial "UPLOADS=3"
  assert_output --partial "--- deploy attempt 2/3 ---"
  assert_output --partial "--- deploy attempt 3/3 ---"
  refute_output --partial "--- deploy attempt 4/3 ---"
}

@test "boucle_do_deploy never retries a deploy that emitted a URL (WARN path preserved)" {
  local driver fixture
  driver=$(mktemp)
  fixture=$(mktemp)
  # A deploy that publishes and THEN fails: re-running it could publish a
  # different tree, so the partial-deploy WARN path must stay single-shot.
  cat > "$fixture" << 'SCRIPT'
#!/usr/bin/env bash
n=$(cat "$BATS_TEST_TMPDIR/attempts" 2> /dev/null || echo 0)
n=$((n + 1))
echo "$n" > "$BATS_TEST_TMPDIR/attempts"
echo "Deployed https://example.com"
echo "✘ [ERROR] post-publish warning"
exit 1
SCRIPT
  chmod +x "$fixture"
  deploy_driver "$driver" "$fixture" 3 "0 0"
  run "$driver"
  rm -f "$driver" "$fixture"
  assert_success
  assert_output --partial "OUT=[https://example.com]"
  assert_output --partial "RC=0"
  assert_output --partial "ATTEMPTS=1"
  assert_output --partial "WARN: deploy exited non-zero (1) but emitted a URL — proceeding (may be a partial deploy)"
  refute_output --partial "deploy: retrying"
}

@test "BOUCLE_DEPLOY_ATTEMPTS=1 reproduces the single-shot deploy" {
  local driver fixture
  driver=$(mktemp)
  fixture=$(mktemp)
  deploy_fixture "$fixture" 0
  deploy_driver "$driver" "$fixture" 1 "0 0"
  run "$driver"
  rm -f "$driver" "$fixture"
  assert_failure
  assert_output --partial "ATTEMPTS=1"
  assert_output --partial "FAIL: deploy exited 1 with no URL"
  refute_output --partial "deploy: retrying"
  refute_output --partial "--- deploy attempt"
}

@test "a non-numeric BOUCLE_DEPLOY_ATTEMPTS falls back to the default instead of crashing" {
  local driver fixture value
  fixture=$(mktemp)
  deploy_fixture "$fixture" 0
  # `abc` would abort the job at the first `[ -gt ]`; `-1` must not slip past
  # the lower clamp. Both mean the documented default (3), never a crash.
  for value in abc -1; do
    driver=$(mktemp)
    deploy_driver "$driver" "$fixture" "$value" "0 0"
    run "$driver"
    rm -f "$driver"
    assert_failure
    assert_output --partial "ATTEMPTS=3"
    assert_output --partial "WARN: BOUCLE_DEPLOY_ATTEMPTS='$value' is not a number — using 3"
    assert_output --partial "FAIL: deploy exited 1 with no URL"
  done
  rm -f "$fixture"
}

@test "BOUCLE_DEPLOY_ATTEMPTS is clamped at both ends (0 -> 1, 99 -> 4)" {
  local driver fixture
  fixture=$(mktemp)
  deploy_fixture "$fixture" 0

  driver=$(mktemp)
  deploy_driver "$driver" "$fixture" 0 "0 0"
  run "$driver"
  rm -f "$driver"
  assert_failure
  assert_output --partial "ATTEMPTS=1"
  assert_output --partial "WARN: BOUCLE_DEPLOY_ATTEMPTS=0 would never deploy — using 1 (single shot)"
  refute_output --partial "deploy: retrying"

  driver=$(mktemp)
  deploy_driver "$driver" "$fixture" 99 "0 0"
  run "$driver"
  rm -f "$driver"
  assert_failure
  # 99 would overflow the deploy job timeout budget: clamp to 4, bounded.
  assert_output --partial "ATTEMPTS=4"
  assert_output --partial "WARN: BOUCLE_DEPLOY_ATTEMPTS=99 clamped to 4"
  rm -f "$fixture"
}

@test "BOUCLE_DEPLOY_RETRY_DELAYS is validated and falls back to the default ladder" {
  local driver fixture value
  fixture=$(mktemp)
  deploy_fixture "$fixture" 0

  # Default (empty) ladder: 20s then 60s, recorded by the sleep stub.
  driver=$(mktemp)
  deploy_driver "$driver" "$fixture" 3 "" stub-sleep
  run "$driver"
  rm -f "$driver"
  assert_failure
  assert_output --partial "SLEPT:20"
  assert_output --partial "SLEPT:60"
  refute_output --partial "WARN: BOUCLE_DEPLOY_RETRY_DELAYS"

  # Garbage and absurd values fall back instead of killing the job in `sleep`.
  for value in abc 9999; do
    driver=$(mktemp)
    deploy_driver "$driver" "$fixture" 3 "$value" stub-sleep
    run "$driver"
    rm -f "$driver"
    assert_failure
    assert_output --partial "WARN: BOUCLE_DEPLOY_RETRY_DELAYS='$value' is not a list of seconds (0-300) — using 20 60"
    assert_output --partial "SLEPT:20"
    assert_output --partial "SLEPT:60"
    assert_output --partial "FAIL: deploy exited 1 with no URL"
  done
  rm -f "$fixture"
}

@test "BOUCLE_DEPLOY_RETRY_BUDGET=0 forbids any retry and still dumps the log" {
  local driver fixture
  driver=$(mktemp)
  fixture=$(mktemp)
  deploy_fixture "$fixture" 0
  # Budget 0: elapsed (>= 0) + wait (0) >= 0, so no attempt 2 may start.
  deploy_driver "$driver" "$fixture" 3 "0 0" "" 0
  run "$driver"
  rm -f "$driver" "$fixture"
  assert_failure
  assert_output --partial "RC=1"
  assert_output --partial "ATTEMPTS=1"
  assert_output --partial "deploy retry budget exhausted"
  assert_output --partial "not starting attempt 2/3"
  refute_output --partial "deploy: retrying in"
  # The guard must not swallow the evidence: the one attempt is still dumped and
  # the failure is still classified, exactly like a single-shot deploy.
  assert_output --partial "UPLOADS=1"
  assert_output --partial "Failed to upload files"
  assert_output --partial "FAIL: deploy exited 1 with no URL"
}

@test "a non-numeric BOUCLE_DEPLOY_RETRY_BUDGET falls back to the default instead of crashing" {
  local driver fixture
  driver=$(mktemp)
  fixture=$(mktemp)
  deploy_fixture "$fixture" 2
  deploy_driver "$driver" "$fixture" 3 "0 0" "" "abc"
  run "$driver"
  rm -f "$driver" "$fixture"
  assert_success
  assert_output --partial "WARN: BOUCLE_DEPLOY_RETRY_BUDGET='abc' is not a number of seconds — using 480"
  # The fallback keeps the ladder usable: attempt 2 runs and publishes.
  assert_output --partial "OUT=[https://example.com]"
  assert_output --partial "ATTEMPTS=2"
}

@test "BOUCLE_DEPLOY_RETRY_BUDGET above one hour is clamped with a WARN" {
  local driver fixture
  driver=$(mktemp)
  fixture=$(mktemp)
  deploy_fixture "$fixture" 2
  deploy_driver "$driver" "$fixture" 2 "0" "" 9999
  run "$driver"
  rm -f "$driver" "$fixture"
  assert_success
  assert_output --partial "clamped to 3600 — it MUST stay under the deploy job timeout"
  assert_output --partial "ATTEMPTS=2"
}

@test "a hung deploy attempt is killed at BOUCLE_DEPLOY_ATTEMPT_TIMEOUT and retried" {
  local driver fixture
  driver=$(mktemp)
  fixture=$(mktemp)
  deploy_hang_fixture "$fixture"
  # Real sleeps here, not the stub: the watchdog needs them. Ceiling 1 s, no backoff.
  deploy_driver "$driver" "$fixture" 3 "0 0" "" "" 1
  run "$driver"
  rm -f "$driver" "$fixture"
  assert_success
  assert_output --partial "deploy: attempt 1 killed after 1s (BOUCLE_DEPLOY_ATTEMPT_TIMEOUT)"
  # The hang became an ordinary no-URL failure, so the existing retry gate fired.
  assert_output --partial "deploy: attempt 1/3 failed (rc=124, no URL emitted)"
  assert_output --partial "OUT=[https://example.com]"
  assert_output --partial "ATTEMPTS=2"
  # The killed attempt's partial output still reaches the single end-of-run dump.
  assert_output --partial "UPLOADS=2"
  # Discriminator: without the watchdog the hung fixture would burn its full 30 s.
  local elapsed
  elapsed=$(echo "$output" | sed -n 's/^ELAPSED=//p')
  [ "$elapsed" -lt 25 ]
}

@test "the attempt watchdog never fires on a healthy deploy" {
  local driver fixture
  driver=$(mktemp)
  fixture=$(mktemp)
  deploy_fixture "$fixture" 1
  deploy_driver "$driver" "$fixture" 3 "0 0" "" "" 60
  run "$driver"
  rm -f "$driver" "$fixture"
  assert_success
  assert_output --partial "OUT=[https://example.com]"
  assert_output --partial "ATTEMPTS=1"
  refute_output --partial "killed after"
  # A backgrounded attempt must not add latency: `wait` reaps it immediately.
  local elapsed
  elapsed=$(echo "$output" | sed -n 's/^ELAPSED=//p')
  [ "$elapsed" -le 3 ]
}

@test "a non-numeric BOUCLE_DEPLOY_ATTEMPT_TIMEOUT falls back to disabled with a WARN" {
  local driver fixture
  driver=$(mktemp)
  fixture=$(mktemp)
  deploy_fixture "$fixture" 1
  deploy_driver "$driver" "$fixture" 2 "0" "" "" "abc"
  run "$driver"
  rm -f "$driver" "$fixture"
  assert_success
  assert_output --partial "WARN: BOUCLE_DEPLOY_ATTEMPT_TIMEOUT='abc' is not a number of seconds — using 0 (disabled)"
  assert_output --partial "ATTEMPTS=1"
  refute_output --partial "killed after"
}

@test "BOUCLE_DEPLOY_ATTEMPT_TIMEOUT above one hour is clamped with a WARN" {
  local driver fixture
  driver=$(mktemp)
  fixture=$(mktemp)
  deploy_fixture "$fixture" 1
  deploy_driver "$driver" "$fixture" 2 "0" "" "" 99999
  run "$driver"
  rm -f "$driver" "$fixture"
  assert_success
  assert_output --partial "WARN: BOUCLE_DEPLOY_ATTEMPT_TIMEOUT=99999 clamped to 3600"
  assert_output --partial "ATTEMPTS=1"
}

# ── boucle_branch_name: locale-independent ASCII slug ─────────────────
# The worker computes the branch name on whatever runner/image picks the
# job up. The slug MUST NOT depend on the process locale: the incident
# (consumer issue #432, "Réponses aux formulaire Je rejoins") produced
# `boucle/432-r-ponses-...` under LC_ALL=C and `boucle/432-réponses-...`
# under a UTF-8 locale — two branches, two open MRs for one issue.

# run_branch_name <locale> <title>: print boucle_branch_name 432 with the
# issue title stubbed and the whole process forced to <locale>.
run_branch_name() {
  local loc="$1" title="$2"
  LC_ALL="$loc" bash -c '
    BOUCLE_FORGE_HOST=h CI_PROJECT_ID=1
    TITLE="$1"
    forge_issue_get() { jq -n --arg t "$TITLE" "{title: \$t}"; }
    source lib/boucle.sh
    boucle_branch_name 432
  ' -- "$title"
}

@test "boucle_branch_name transliterates accents to ASCII under LC_ALL=C" {
  # é must fold to e, never collapse to '-' (the old byte-wise collapse)
  # and never survive into the branch name.
  run run_branch_name C "Réponses aux formulaire Je rejoins"
  assert_success
  assert_output "boucle/432-reponses-aux-formulaire-je-rejoins"
}

@test "boucle_branch_name gives the same slug under C and every available UTF-8 locale" {
  # The invariant: the name is a function of the title ONLY. A UTF-8
  # locale must not keep the accented letter where C drops it.
  local loc checked=0 out
  while IFS= read -r loc; do
    [ -n "$loc" ] || continue
    checked=$((checked + 1))
    out=$(run_branch_name "$loc" "Réponses aux formulaire Je rejoins")
    [ "$out" = "boucle/432-reponses-aux-formulaire-je-rejoins" ] \
      || fail "locale '$loc' produced '$out' (expected the C-locale slug)"
  done < <(locale -a 2> /dev/null | grep -iE '^(C|fr_FR|en_US)\.utf-?8$')
  [ "$checked" -gt 0 ] || skip "no UTF-8 locale installed (C.utf8/fr_FR.UTF-8/en_US.UTF-8)"
}

@test "boucle_branch_name transliterates the whole accented Latin set" {
  # é/è/ê/ë→e, à/â/ä→a, ç→c, ñ→n, ô/ö→o, ù/û/ü→u, î/ï→i, œ→oe, æ→ae, ß→ss
  # — upper-case equivalents included (they are lowercased after folding).
  run run_branch_name C "ÉÀÇñ Ùü Îï Œ æ ß"
  assert_success
  assert_output "boucle/432-eacn-uu-ii-oe-ae-ss"
}

@test "boucle_branch_name leaves an ASCII title untouched" {
  run run_branch_name C "Fix the login form"
  assert_success
  assert_output "boucle/432-fix-the-login-form"
}

@test "boucle_branch_name keeps ASCII-only output for a non-Latin title (falls back to boucle/<iid>)" {
  # No Latin transliteration exists for CJK/Arabic: the slug collapses to
  # nothing, so the protocol key alone is the deterministic branch name.
  run run_branch_name C "日本語のタイトル"
  assert_success
  assert_output "boucle/432"

  run run_branch_name C "إصلاح النموذج"
  assert_success
  assert_output "boucle/432"
}

@test "boucle_branch_name falls back to boucle/<iid> for an empty title" {
  run run_branch_name C ""
  assert_success
  assert_output "boucle/432"
}

@test "boucle_branch_name emits an ASCII-only slug matching the branch grammar" {
  local out
  out=$(run_branch_name C "Réponses aux formulaire Je rejoins — 2026!")
  [ "$out" = "boucle/432-reponses-aux-formulaire-je-rejoins-2026" ] \
    || fail "unexpected slug '$out'"
  printf '%s' "$out" | LC_ALL=C grep -qE '^boucle/[0-9]+(-[a-z0-9]+)*$' \
    || fail "slug '$out' is not ASCII [a-z0-9-]"
}

@test "post-merge self mode exits 1 when forge_issue_note fails and does not label" {
  local helper_script
  helper_script=$(mktemp)
  cat > "$helper_script" << 'HELPER'
#!/usr/bin/env bash
BOUCLE_ISSUE=42
BOUCLE_DEPLOY_MODE=self
BOUCLE_DEPLOY_CMD="echo FAILED; exit 1"
BOUCLE_BUILD_CMD="echo BUILD_RAN"
BOUCLE_BUILD_OUTPUT=""
BOUCLE_DEFAULT_BRANCH=main
BOUCLE_FORGE_HOST=github.com
BOUCLE_PROJECT_ID=1
forge_issue_note() { return 1; }
source lib/boucle.sh
source lib/boucle-ci/post-merge.sh
boucle_ci_post_merge
HELPER
  chmod +x "$helper_script"
  run "$helper_script"
  rm -f "$helper_script"
  assert_failure
  assert_output --partial "FAIL: deploy failed in post-merge self mode (note could not be posted)"
}
