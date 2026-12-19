#!/usr/bin/env bats
# test/catchup.bats — catchup stage tests (#282, #79).
#
# The catchup state vocabulary lives in exactly one place (catchup.sh top
# level). These tests execute the routing — they do not grep the source shape.
# #282: the old regex kept the "boucle:" prefix while the case arms matched
# the bare word, so every detail-labelled issue left TARGET unset and died on
# "TARGET: unbound variable". The pure helpers below are the routing seam;
# the integration tests run boucle_ci_catchup end to end with stubbed forge
# calls.

setup() {
  load 'test_helper/bats-support/load'
  load 'test_helper/bats-assert/load'
  export BOUCLE_HOME="$PWD"
  # Production sources lib/boucle.sh before every stage (lib/boucle-ci.sh).
  # catchup_detail_state calls boucle_normalize_label from it.
  source lib/boucle.sh
  source lib/boucle-ci/catchup.sh
}

# run_catchup_with_labels <labels-json>: run boucle_ci_catchup in a subshell
# with the forge layer stubbed. Side effects are written to files named by the
# exported NOTE_FILE / LABEL_FILE / CHAIN_FILE.
run_catchup_with_labels() {
  local labels_json="$1"
  run env -i \
    PATH="$PATH" \
    BOUCLE_HOME="$PWD" \
    BOUCLE_ISSUE=399 \
    ISSUE_JSON="{\"state\":\"open\",\"labels\":$labels_json}" \
    NOTE_FILE="$NOTE_FILE" \
    LABEL_FILE="$LABEL_FILE" \
    CHAIN_FILE="$CHAIN_FILE" \
    bash -c '
      set -u
      source lib/boucle.sh
      source lib/boucle-ci/catchup.sh
      forge_issue_get() { printf "%s\n" "$ISSUE_JSON"; }
      forge_issue_note() { printf "%s\n" "$2" > "$NOTE_FILE"; }
      forge_mr_lookup_by_branch() { :; }
      forge_mr_get() { printf "%s\n" "{}"; }
      forge_mr_term() { printf "%s\n" "PR"; }
      forge_pipeline_list_active() { printf "%s\n" "[]"; }
      set_boucle_label() { printf "%s\n" "$2" > "$LABEL_FILE"; }
      boucle_board_upsert() { :; }
      boucle_branch_name() { printf "%s\n" "boucle/399"; }
      forge_branch_delete() { :; }
      chain_to_role() { printf "%s\n" "$2" > "$CHAIN_FILE"; }
      boucle_ci_catchup
    '
}

@test "lib/boucle-ci/catchup.sh parses without syntax error" {
  run bash -n lib/boucle-ci/catchup.sh
  assert_success
}

@test "catchup: no blanket closed-issue guard (removed for #79)" {
  # The blanket "if ISSUE_STATE=closed → exit 0" guard must be gone.
  # The label-based routing handles terminal states correctly.
  run grep -q 'ISSUE_STATE" = "closed"' lib/boucle-ci/catchup.sh
  assert_failure
}

@test "catchup_detail_state extracts the bare detail state for every state" {
  local state
  [ -n "$BOUCLE_CATCHUP_STATES" ] || fail "BOUCLE_CATCHUP_STATES is empty — the vocabulary is not defined"
  for state in $BOUCLE_CATCHUP_STATES; do
    run catchup_detail_state "boucle::status::human,boucle:$state,size:s"
    assert_success
    assert_output "$state"
  done
}

@test "catchup_detail_state ignores gross-axis, flags and non-boucle labels" {
  # The gross axis (boucle::status::*), transient flags/tags, the reserved
  # labels and a non-boucle label all start with/contain "boucle" — none of
  # them is a routable detail state.
  run catchup_detail_state "boucle::status::human,boucle:approved,boucle:dnd,boucle:autonomous,boucle:recurring,boucle:board,boucle:scheduled,boucle:retro,boucle:report,size:s"
  assert_success
  assert_output ""
}

@test "catchup_detail_state returns empty when no detail label is present" {
  run catchup_detail_state "boucle::status::human,size:s"
  assert_success
  assert_output ""

  run catchup_detail_state ""
  assert_success
  assert_output ""
}

@test "catchup_detail_state tolerates a missing argument under set -u" {
  # The helpers must not reproduce the defect class they exist to end: a
  # missing positional must not die on "unbound variable".
  run bash -c 'set -u; source lib/boucle-ci/catchup.sh; catchup_detail_state'
  assert_success
  assert_output ""
}

@test "catchup_route_state tolerates missing arguments under set -u" {
  run bash -c 'set -u; source lib/boucle-ci/catchup.sh; catchup_route_state'
  assert_success
  assert_output "skip"
}

@test "catchup_route_state maps approval to done" {
  run catchup_route_state approval 399
  assert_success
  assert_output "done"
}

@test "catchup_route_state maps pre-approval detail states to human" {
  local state
  for state in triage needs-info spec-review todo working review; do
    run catchup_route_state "$state" 399
    assert_success
    assert_output "human"
  done
}

@test "catchup_route_state skips terminal and in-progress states" {
  local state
  for state in done human split blocked merging; do
    run catchup_route_state "$state" 399
    assert_success
    assert_output "skip"
  done
}

@test "catchup_route_state skips an empty state (outside the loop)" {
  run catchup_route_state "" 399
  assert_success
  assert_output "skip"
}

@test "catchup_route_state skips an unrecognised state with a stated reason" {
  run catchup_route_state bogus 399
  assert_success
  assert_output --partial "skip"
  assert_output --partial "[boucle] skip: catchup cannot route issue #399"
  assert_output --partial "unrecognised detail label bogus"
  refute_output --partial "unbound variable"
}

@test "catchup_detail_state canonicalizes boucle label spellings" {
  run catchup_detail_state "boucle::todo"
  assert_success
  assert_output "todo"

  run catchup_detail_state "boucle: todo"
  assert_success
  assert_output "todo"
}

@test "catchup: every state in the vocabulary routes without an unrecognised-label error" {
  # Completeness: this fails when a state is added to the vocabulary without
  # a routing decision — the exact silent fall-through #282 fixed.
  local state
  [ -n "$BOUCLE_CATCHUP_STATES" ] || fail "BOUCLE_CATCHUP_STATES is empty — the vocabulary is not defined"
  for state in $BOUCLE_CATCHUP_STATES; do
    run catchup_route_state "$state" 282
    assert_success
    assert_output --regexp '^(done|human|skip)$'
  done
}

@test "catchup: the three vocabulary lists are disjoint and form the union" {
  local word seen=" "
  for word in $BOUCLE_CATCHUP_TO_DONE $BOUCLE_CATCHUP_TO_HUMAN $BOUCLE_CATCHUP_TERMINAL; do
    case "$seen" in
      *" $word "*) fail "state '$word' appears in more than one vocabulary list" ;;
    esac
    seen="$seen$word "
  done
  [ "$BOUCLE_CATCHUP_STATES" = "$BOUCLE_CATCHUP_TO_DONE $BOUCLE_CATCHUP_TO_HUMAN $BOUCLE_CATCHUP_TERMINAL" ] \
    || fail "BOUCLE_CATCHUP_STATES is not the union of the three lists"
}

@test "catchup run: boucle:approval targets done, audits, chains post-merge, exits 0" {
  NOTE_FILE="$(mktemp)"
  LABEL_FILE="$(mktemp)"
  CHAIN_FILE="$(mktemp)"
  run_catchup_with_labels '[{"name":"boucle::status::human"},{"name":"boucle:approval"},{"name":"size:s"}]'
  assert_success
  assert_output --partial "carries boucle detail state 'approval'"
  assert_output --partial "was boucle:approval → now boucle:done"
  grep -q 'state=approval target=done' "$NOTE_FILE"
  [ "$(cat "$LABEL_FILE")" = "boucle:merging" ]
  [ "$(cat "$CHAIN_FILE")" = "post-merge" ]
  rm -f "$NOTE_FILE" "$LABEL_FILE" "$CHAIN_FILE"
}

@test "catchup run: boucle:working targets human, audits, chains post-merge, exits 0" {
  NOTE_FILE="$(mktemp)"
  LABEL_FILE="$(mktemp)"
  CHAIN_FILE="$(mktemp)"
  run_catchup_with_labels '[{"name":"boucle::status::human"},{"name":"boucle:working"},{"name":"size:s"}]'
  assert_success
  assert_output --partial "carries boucle detail state 'working'"
  assert_output --partial "was boucle:working → now boucle:human"
  grep -q 'state=working target=human' "$NOTE_FILE"
  [ "$(cat "$LABEL_FILE")" = "boucle:merging" ]
  [ "$(cat "$CHAIN_FILE")" = "post-merge" ]
  rm -f "$NOTE_FILE" "$LABEL_FILE" "$CHAIN_FILE"
}

@test "catchup run: a terminal state skips with exit 0 and no chain" {
  NOTE_FILE="$(mktemp)"
  LABEL_FILE="$(mktemp)"
  CHAIN_FILE="$(mktemp)"
  rm -f "$NOTE_FILE" "$LABEL_FILE" "$CHAIN_FILE"
  run_catchup_with_labels '[{"name":"boucle::status::done"},{"name":"boucle:done"},{"name":"size:s"}]'
  assert_success
  assert_output --partial "already at terminal/in-progress state boucle:done"
  [ ! -e "$NOTE_FILE" ]
  [ ! -e "$LABEL_FILE" ]
  [ ! -e "$CHAIN_FILE" ]
  rm -f "$NOTE_FILE" "$LABEL_FILE" "$CHAIN_FILE"
}

@test "catchup run: an issue with no boucle detail label skips with exit 0" {
  NOTE_FILE="$(mktemp)"
  LABEL_FILE="$(mktemp)"
  CHAIN_FILE="$(mktemp)"
  rm -f "$NOTE_FILE" "$LABEL_FILE" "$CHAIN_FILE"
  run_catchup_with_labels '[{"name":"boucle::status::human"},{"name":"size:s"}]'
  assert_success
  assert_output --partial "carries boucle detail state '<none>'"
  assert_output --partial "no boucle label — outside the loop"
  [ ! -e "$NOTE_FILE" ]
  [ ! -e "$LABEL_FILE" ]
  [ ! -e "$CHAIN_FILE" ]
  rm -f "$NOTE_FILE" "$LABEL_FILE" "$CHAIN_FILE"
}

@test "catchup run: a doubled-colon boucle label reconciles instead of leaving TARGET unset (#305)" {
  NOTE_FILE="$(mktemp)"
  LABEL_FILE="$(mktemp)"
  CHAIN_FILE="$(mktemp)"
  rm -f "$NOTE_FILE" "$LABEL_FILE" "$CHAIN_FILE"
  run_catchup_with_labels '[{"name":"boucle::status::human"},{"name":"boucle::todo"},{"name":"size:s"}]'
  assert_success
  assert_output --partial "carries boucle detail state 'todo'"
  assert_output --partial "was boucle:todo → now boucle:human"
  refute_output --partial "unbound variable"
  grep -q 'state=todo target=human' "$NOTE_FILE"
  [ "$(cat "$LABEL_FILE")" = "boucle:merging" ]
  [ "$(cat "$CHAIN_FILE")" = "post-merge" ]
  rm -f "$NOTE_FILE" "$LABEL_FILE" "$CHAIN_FILE"
}
