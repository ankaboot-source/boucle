#!/usr/bin/env bats
# test/payload-helpers.bats — input-derived value helpers (#305).
#
# A webhook payload, a forge list response and a human's branch/label naming
# are input the pipeline does not control. These tests pin the helpers that
# turn a missing field or a variant spelling into a value, a default, or a
# skip with a reason — never an unbound-variable kill.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  export BOUCLE_HOME="$PWD"
  # shellcheck disable=SC1091
  source lib/boucle.sh
  PAYLOAD="$BATS_TEST_TMPDIR/payload.json"
}

@test "require_json_field reads a present field" {
  printf '%s' '{"merge_request":{"source_branch":"boucle/123-slug"}}' > "$PAYLOAD"
  run require_json_field "$PAYLOAD" '.merge_request.source_branch'
  assert_success
  assert_output "boucle/123-slug"
}

@test "require_json_field falls back to the default and records the substitution" {
  printf '%s' '{"merge_request":{"iid":7}}' > "$PAYLOAD"
  run require_json_field "$PAYLOAD" '.merge_request.source_branch' "unknown"
  assert_success
  assert_output --partial "unknown"
  assert_output --partial "[boucle] default: .merge_request.source_branch absent"
}

@test "require_json_field returns status 1 on a missing field without a default" {
  printf '%s' '{"merge_request":{"iid":7}}' > "$PAYLOAD"
  run require_json_field "$PAYLOAD" '.merge_request.source_branch'
  assert_failure
  assert_output ""
}

@test "require_json_field survives a malformed payload" {
  printf '%s' 'not json' > "$PAYLOAD"
  run require_json_field "$PAYLOAD" '.merge_request.source_branch'
  assert_failure
  assert_output ""
  refute_output --partial "unbound variable"
}

@test "require_json_field preserves a boolean false value" {
  printf '%s' '{"object_attributes":{"system":false}}' > "$PAYLOAD"
  run require_json_field "$PAYLOAD" '.object_attributes.system' "true"
  assert_success
  assert_output "false"
}

@test "require_json_field tolerates missing arguments under set -u" {
  run bash -c 'set -u; source "$BOUCLE_HOME/lib/boucle.sh"; require_json_field'
  assert_failure
  refute_output --partial "unbound variable"
}

@test "boucle_skip prints the machine-readable marker and exits 0" {
  run bash -c 'set -euo pipefail; source "$BOUCLE_HOME/lib/boucle.sh"; boucle_skip "note on MR has no source_branch"'
  assert_success
  assert_output "[boucle] skip: note on MR has no source_branch"
}

@test "boucle_skip routes through dispatch_noop when the dispatch stage is loaded" {
  run bash -c '
    set -euo pipefail
    source "$BOUCLE_HOME/lib/boucle.sh"
    # The real dispatch_noop prints the marker itself (#372): the stub only
    # needs to show that it was called, with the reason forwarded.
    dispatch_noop() { printf "noop(%s)\n" "$1"; exit 0; }
    boucle_skip "payload shape variant"
  '
  assert_success
  assert_output "noop(payload shape variant)"
}

@test "boucle_normalize_label strips the boucle namespace and separator variants" {
  run boucle_normalize_label "boucle:todo"
  assert_success
  assert_output "todo"

  run boucle_normalize_label "boucle::todo"
  assert_success
  assert_output "todo"

  run boucle_normalize_label "boucle: todo"
  assert_success
  assert_output "todo"

  run boucle_normalize_label "boucle::status::bot"
  assert_success
  assert_output "status::bot"

  run boucle_normalize_label "size:s"
  assert_success
  assert_output "size:s"
}

@test "boucle_branch_issue_iid canonicalizes the loop branch forms" {
  run boucle_branch_issue_iid "boucle/123-slug"
  assert_success
  assert_output "123"

  run boucle_branch_issue_iid "refs/heads/boucle/456-slug"
  assert_success
  assert_output "456"
}

@test "boucle_branch_issue_iid rejects a branch outside the loop" {
  run boucle_branch_issue_iid "feature/foo"
  assert_failure
  assert_output ""

  # A bare numeric branch is NOT a loop branch: treating any such branch as
  # a boucle MR would let a human's unrelated branch trigger the loop.
  run boucle_branch_issue_iid "789"
  assert_failure
  assert_output ""
}
